// SPDX-License-Identifier: GPL-2.0
/*
 * Linux blk-mq Platform Block Driver for Lichuang-G1 GD32F303 ARM-SD Bridge
 * Exposes the MicroSD card attached to GD32F303 SPI2 as /dev/g1sd
 *
 * MMIO Base: 0xF102_0000 (size 0x2000), PLIC IRQ 3
 * Supports up to 4 KiB (8 sectors) per hardware transaction via +0x1000 buffer.
 */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/io.h>
#include <linux/interrupt.h>
#include <linux/completion.h>
#include <linux/mutex.h>
#include <linux/blkdev.h>
#include <linux/blk-mq.h>

#define REG_CTRL         0x000
#define REG_STATUS       0x004
#define REG_LBA          0x008
#define REG_INFO_SECTORS 0x00C
#define REG_CAPS         0x010
#define REG_SECTOR_BUF   0x200
#define REG_DATA_BUF     0x1000

#define CTRL_START       BIT(0)
#define CTRL_IRQ_EN      BIT(1)
#define CTRL_CMD_INFO    (1U << 2)
#define CTRL_CMD_READ    (2U << 2)
#define CTRL_CMD_WRITE   (3U << 2)
#define CTRL_SEC_CNT(n)  (((n) & 0xFU) << 4)
#define CTRL_CLK_DIV(d)  (((d) & 0xFFU) << 8)

#define STAT_BUSY        BIT(0)
#define STAT_DONE        BIT(1)
#define STAT_ERR         BIT(2)

#define MAX_BATCH_SECTORS 8U

struct g1_sdbridge {
	void __iomem *base;
	int irq;
	struct completion done;
	struct mutex lock;
	struct blk_mq_tag_set tag_set;
	struct gendisk *disk;
	u32 sectors;
	u32 max_batch;
	u32 buf_offset;
};

static irqreturn_t g1_sdbridge_isr(int irq, void *dev_id)
{
	struct g1_sdbridge *dev = dev_id;
	u32 st = readl(dev->base + REG_STATUS);

	if (!(st & STAT_DONE))
		return IRQ_NONE;

	writel(STAT_DONE, dev->base + REG_STATUS);
	complete(&dev->done);
	return IRQ_HANDLED;
}

static int g1_sdbridge_exec(struct g1_sdbridge *dev, u32 cmd, u32 lba, u32 nsec)
{
	u32 st;
	u32 ctrl;

	reinit_completion(&dev->done);
	writel(STAT_DONE | STAT_ERR, dev->base + REG_STATUS);
	writel(lba, dev->base + REG_LBA);
	/* Use clk_div=0 so hardware MIN_DIV selects optimal safe clock (9 on FPGA, 1 in sim) */
	ctrl = CTRL_CLK_DIV(0) | cmd | CTRL_IRQ_EN | CTRL_START;
	if (dev->max_batch > 1U && nsec >= 1U)
		ctrl |= CTRL_SEC_CNT(nsec);
	writel(ctrl, dev->base + REG_CTRL);

	if (!wait_for_completion_timeout(&dev->done, msecs_to_jiffies(2000)))
		return -ETIMEDOUT;

	st = readl(dev->base + REG_STATUS);
	return (st & STAT_ERR) ? -EIO : 0;
}

static blk_status_t g1_sdbridge_queue_rq(struct blk_mq_hw_ctx *hctx,
					 const struct blk_mq_queue_data *bd)
{
	struct request *rq = bd->rq;
	struct g1_sdbridge *dev = hctx->queue->queuedata;
	struct req_iterator iter;
	struct bio_vec bvec;
	sector_t lba = blk_rq_pos(rq);
	bool is_write = rq_data_dir(rq) == WRITE;
	void __iomem *buf_base = dev->base + dev->buf_offset;
	int ret = 0;

	blk_mq_start_request(rq);
	mutex_lock(&dev->lock);

	rq_for_each_segment(bvec, rq, iter) {
		void *kaddr = kmap_local_page(bvec.bv_page) + bvec.bv_offset;
		unsigned int nsec = bvec.bv_len >> 9;
		unsigned int s = 0;

		while (s < nsec) {
			unsigned int chunk = min_t(unsigned int, nsec - s, dev->max_batch);
			unsigned int words = chunk << 7; /* 128 u32 words per 512B sector */
			u32 *buf = (u32 *)((u8 *)kaddr + (s << 9));
			unsigned int w;

			if (is_write) {
				for (w = 0; w < words; w++)
					writel_relaxed(buf[w], buf_base + (w << 2));
				wmb();
				ret = g1_sdbridge_exec(dev, CTRL_CMD_WRITE, (u32)(lba + s), chunk);
			} else {
				ret = g1_sdbridge_exec(dev, CTRL_CMD_READ, (u32)(lba + s), chunk);
				if (!ret) {
					rmb();
					for (w = 0; w < words; w++)
						buf[w] = readl_relaxed(buf_base + (w << 2));
				}
			}
			if (ret)
				break;
			s += chunk;
		}
		kunmap_local(kaddr);
		if (ret)
			break;
		lba += nsec;
	}

	mutex_unlock(&dev->lock);
	blk_mq_end_request(rq, ret ? BLK_STS_IOERR : BLK_STS_OK);
	return BLK_STS_OK;
}

static const struct blk_mq_ops g1_mq_ops = {
	.queue_rq = g1_sdbridge_queue_rq,
};

static const struct block_device_operations g1_fops = {
	.owner = THIS_MODULE,
};

static int g1_sdbridge_probe(struct platform_device *pdev)
{
	struct g1_sdbridge *dev;
	u32 caps;
	int ret;

	dev = devm_kzalloc(&pdev->dev, sizeof(*dev), GFP_KERNEL);
	if (!dev)
		return -ENOMEM;

	dev->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(dev->base))
		return PTR_ERR(dev->base);

	dev->irq = platform_get_irq(pdev, 0);
	if (dev->irq < 0)
		return dev->irq;

	init_completion(&dev->done);
	mutex_init(&dev->lock);

	caps = readl(dev->base + REG_CAPS);
	if ((caps >> 16) == 1U && (caps & 0xFFFFU) >= 2U) {
		dev->max_batch = min_t(u32, caps & 0xFFFFU, MAX_BATCH_SECTORS);
		dev->buf_offset = REG_DATA_BUF;
	} else {
		dev->max_batch = 1U;
		dev->buf_offset = REG_SECTOR_BUF;
	}

	ret = devm_request_irq(&pdev->dev, dev->irq, g1_sdbridge_isr,
			       0, "g1-sdbridge", dev);
	if (ret)
		return ret;

	ret = g1_sdbridge_exec(dev, CTRL_CMD_INFO, 0, 1);
	if (ret) {
		dev_warn(&pdev->dev, "GD32 SD bridge not ready (err=%d)\n", ret);
		return -ENODEV;
	}
	dev->sectors = readl(dev->base + REG_INFO_SECTORS);
	dev_info(&pdev->dev, "GD32 MicroSD detected: %u sectors (%u MiB, batch=%u sectors/%u KiB)\n",
		 dev->sectors, dev->sectors >> 11, dev->max_batch, dev->max_batch >> 1);

	dev->tag_set.ops = &g1_mq_ops;
	dev->tag_set.nr_hw_queues = 1;
	dev->tag_set.queue_depth = 16;
	dev->tag_set.numa_node = NUMA_NO_NODE;
	dev->tag_set.flags = BLK_MQ_F_SHOULD_MERGE | BLK_MQ_F_BLOCKING;

	ret = blk_mq_alloc_tag_set(&dev->tag_set);
	if (ret)
		return ret;

	dev->disk = blk_mq_alloc_disk(&dev->tag_set, dev);
	if (IS_ERR(dev->disk)) {
		blk_mq_free_tag_set(&dev->tag_set);
		return PTR_ERR(dev->disk);
	}

	snprintf(dev->disk->disk_name, DISK_NAME_LEN, "g1sd");
	dev->disk->fops = &g1_fops;
	dev->disk->private_data = dev;
	blk_queue_logical_block_size(dev->disk->queue, 512);
	blk_queue_physical_block_size(dev->disk->queue, dev->max_batch << 9);
	blk_queue_max_hw_sectors(dev->disk->queue, 64);
	set_capacity(dev->disk, dev->sectors);

	platform_set_drvdata(pdev, dev);
	ret = add_disk(dev->disk);
	if (ret) {
		put_disk(dev->disk);
		blk_mq_free_tag_set(&dev->tag_set);
		return ret;
	}
	return 0;
}

static int g1_sdbridge_remove(struct platform_device *pdev)
{
	struct g1_sdbridge *dev = platform_get_drvdata(pdev);

	del_gendisk(dev->disk);
	put_disk(dev->disk);
	blk_mq_free_tag_set(&dev->tag_set);
	return 0;
}

static const struct of_device_id g1_sdbridge_of_match[] = {
	{ .compatible = "lichuang,g1-sdbridge" },
	{}
};
MODULE_DEVICE_TABLE(of, g1_sdbridge_of_match);

static struct platform_driver g1_sdbridge_driver = {
	.probe  = g1_sdbridge_probe,
	.remove = g1_sdbridge_remove,
	.driver = {
		.name           = "g1-sdbridge",
		.of_match_table = g1_sdbridge_of_match,
	},
};
module_platform_driver(g1_sdbridge_driver);

MODULE_DESCRIPTION("Lichuang-G1 GD32F303 SPI0 ARM-SD Block Device Driver (4 KiB Batch)");
MODULE_LICENSE("GPL");
