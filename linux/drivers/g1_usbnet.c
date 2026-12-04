// SPDX-License-Identifier: GPL-2.0
/*
 * Lichuang LogicPi FPGA-G1 USB 1.1 Full-Speed CDC-ECM Virtual NIC Driver
 * Hardware: usb_cdc_ecm_dev.v @ 0xF104_0000 (8 KiB MMIO, PLIC IRQ 5)
 */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/io.h>
#include <linux/interrupt.h>
#include <linux/netdevice.h>
#include <linux/etherdevice.h>
#include <linux/skbuff.h>
#include <linux/spinlock.h>

#define REG_CTRL      0x000
#define REG_STATUS    0x004
#define REG_TX_LEN    0x008
#define REG_IRQ_STAT  0x00C
#define REG_DBG_CNT   0x010
#define RX_BUF_OFF    0x0800
#define TX_BUF_OFF    0x1000

#define CTRL_CONNECT  BIT(0)
#define CTRL_IRQ_EN   BIT(1)
#define CTRL_RX_ACK   BIT(2)
#define CTRL_TX_START BIT(3)

#define ST_RX_READY   BIT(0)
#define ST_TX_BUSY    BIT(1)
#define ST_CONFIGURED BIT(2)

#define IRQ_RX_DONE   BIT(0)
#define IRQ_TX_DONE   BIT(1)
#define IRQ_CFG_CHG   BIT(2)

#define MAX_ETH_FRAME 1536

struct g1_usbnet {
	void __iomem *base;
	int irq;
	struct net_device *ndev;
	spinlock_t lock;
};

static void g1_usbnet_drain_rx(struct g1_usbnet *priv)
{
	struct net_device *ndev = priv->ndev;
	u32 st = readl(priv->base + REG_STATUS);

	if (!(st & ST_RX_READY))
		return;

	u32 len = (st >> 16) & 0x0FFF;
	if (len >= ETH_HLEN && len <= MAX_ETH_FRAME) {
		struct sk_buff *skb = netdev_alloc_skb_ip_align(ndev, len);
		if (skb) {
			u8 *dst = skb_put(skb, len);
			u32 words = len >> 2;
			u32 rem = len & 3;
			u32 i;

			for (i = 0; i < words; i++) {
				u32 w = readl_relaxed(priv->base + RX_BUF_OFF + (i << 2));
				put_unaligned_le32(w, dst + (i << 2));
			}
			if (rem) {
				u32 w = readl_relaxed(priv->base + RX_BUF_OFF + (words << 2));
				for (i = 0; i < rem; i++)
					dst[(words << 2) + i] = (u8)(w >> (i * 8));
			}
			rmb();

			skb->protocol = eth_type_trans(skb, ndev);
			ndev->stats.rx_packets++;
			ndev->stats.rx_bytes += len;
			netif_rx(skb);
		} else {
			ndev->stats.rx_dropped++;
		}
	} else {
		ndev->stats.rx_length_errors++;
	}

	/* Release RX buffer back to USB 48 MHz domain */
	writel(CTRL_CONNECT | CTRL_IRQ_EN | CTRL_RX_ACK, priv->base + REG_CTRL);
}

static irqreturn_t g1_usbnet_irq(int irq, void *dev_id)
{
	struct g1_usbnet *priv = dev_id;
	struct net_device *ndev = priv->ndev;
	unsigned long flags;
	u32 istat, st;

	spin_lock_irqsave(&priv->lock, flags);
	istat = readl(priv->base + REG_IRQ_STAT);
	if (!istat) {
		spin_unlock_irqrestore(&priv->lock, flags);
		return IRQ_NONE;
	}
	writel(istat, priv->base + REG_IRQ_STAT);

	st = readl(priv->base + REG_STATUS);

	if (istat & IRQ_CFG_CHG) {
		if (st & ST_CONFIGURED) {
			netif_carrier_on(ndev);
			if (!(st & ST_TX_BUSY))
				netif_wake_queue(ndev);
		} else {
			netif_carrier_off(ndev);
		}
	}

	if ((istat & IRQ_RX_DONE) || (st & ST_RX_READY))
		g1_usbnet_drain_rx(priv);

	if ((istat & IRQ_TX_DONE) && !(st & ST_TX_BUSY))
		netif_wake_queue(ndev);

	spin_unlock_irqrestore(&priv->lock, flags);
	return IRQ_HANDLED;
}

static int g1_usbnet_open(struct net_device *ndev)
{
	struct g1_usbnet *priv = netdev_priv(ndev);
	unsigned long flags;
	u32 st;

	spin_lock_irqsave(&priv->lock, flags);
	writel(0x7, priv->base + REG_IRQ_STAT);
	writel(CTRL_CONNECT | CTRL_IRQ_EN, priv->base + REG_CTRL);

	st = readl(priv->base + REG_STATUS);
	if (st & ST_CONFIGURED)
		netif_carrier_on(ndev);
	else
		netif_carrier_off(ndev);

	if (st & ST_RX_READY)
		g1_usbnet_drain_rx(priv);

	netif_start_queue(ndev);
	spin_unlock_irqrestore(&priv->lock, flags);
	return 0;
}

static int g1_usbnet_stop(struct net_device *ndev)
{
	struct g1_usbnet *priv = netdev_priv(ndev);
	unsigned long flags;

	spin_lock_irqsave(&priv->lock, flags);
	netif_stop_queue(ndev);
	/* Keep USB connected (enumerated on host), just mask interrupts */
	writel(CTRL_CONNECT, priv->base + REG_CTRL);
	spin_unlock_irqrestore(&priv->lock, flags);
	return 0;
}

static netdev_tx_t g1_usbnet_start_xmit(struct sk_buff *skb, struct net_device *ndev)
{
	struct g1_usbnet *priv = netdev_priv(ndev);
	unsigned long flags;
	u32 st, len, words, rem, i;
	const u8 *src;

	if (skb->len > MAX_ETH_FRAME || skb->len == 0) {
		dev_kfree_skb_any(skb);
		ndev->stats.tx_dropped++;
		return NETDEV_TX_OK;
	}

	spin_lock_irqsave(&priv->lock, flags);
	st = readl(priv->base + REG_STATUS);
	if (!(st & ST_CONFIGURED)) {
		spin_unlock_irqrestore(&priv->lock, flags);
		dev_kfree_skb_any(skb);
		ndev->stats.tx_carrier_errors++;
		return NETDEV_TX_OK;
	}
	if (st & ST_TX_BUSY) {
		netif_stop_queue(ndev);
		spin_unlock_irqrestore(&priv->lock, flags);
		return NETDEV_TX_BUSY;
	}

	len = skb->len;
	src = skb->data;
	words = len >> 2;
	rem = len & 3;

	for (i = 0; i < words; i++) {
		u32 w = get_unaligned_le32(src + (i << 2));
		writel_relaxed(w, priv->base + TX_BUF_OFF + (i << 2));
	}
	if (rem) {
		u32 w = 0;
		for (i = 0; i < rem; i++)
			w |= ((u32)src[(words << 2) + i]) << (i * 8);
		writel_relaxed(w, priv->base + TX_BUF_OFF + (words << 2));
	}
	wmb();

	writel(len, priv->base + REG_TX_LEN);
	writel(CTRL_CONNECT | CTRL_IRQ_EN | CTRL_TX_START, priv->base + REG_CTRL);
	netif_stop_queue(ndev);

	ndev->stats.tx_packets++;
	ndev->stats.tx_bytes += len;
	spin_unlock_irqrestore(&priv->lock, flags);

	dev_kfree_skb_any(skb);
	return NETDEV_TX_OK;
}

static void g1_usbnet_tx_timeout(struct net_device *ndev, unsigned int txqueue)
{
	struct g1_usbnet *priv = netdev_priv(ndev);
	u32 st = readl(priv->base + REG_STATUS);

	if (!(st & ST_TX_BUSY))
		netif_wake_queue(ndev);
}

static const struct net_device_ops g1_usbnet_ops = {
	.ndo_open       = g1_usbnet_open,
	.ndo_stop       = g1_usbnet_stop,
	.ndo_start_xmit = g1_usbnet_start_xmit,
	.ndo_tx_timeout = g1_usbnet_tx_timeout,
};

static int g1_usbnet_probe(struct platform_device *pdev)
{
	static const u8 dev_mac[ETH_ALEN] = { 0x02, 0x47, 0x31, 0x00, 0x00, 0x02 };
	struct net_device *ndev;
	struct g1_usbnet *priv;
	int ret;

	ndev = alloc_etherdev(sizeof(*priv));
	if (!ndev)
		return -ENOMEM;

	SET_NETDEV_DEV(ndev, &pdev->dev);
	strscpy(ndev->name, "usb%d", IFNAMSIZ);
	eth_hw_addr_set(ndev, dev_mac);
	ndev->netdev_ops = &g1_usbnet_ops;
	ndev->watchdog_timeo = 2 * HZ;

	priv = netdev_priv(ndev);
	priv->ndev = ndev;
	spin_lock_init(&priv->lock);

	priv->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(priv->base)) {
		ret = PTR_ERR(priv->base);
		goto err_free;
	}

	priv->irq = platform_get_irq(pdev, 0);
	if (priv->irq < 0) {
		ret = priv->irq;
		goto err_free;
	}

	ret = devm_request_irq(&pdev->dev, priv->irq, g1_usbnet_irq, 0,
			       "g1-usbnet", priv);
	if (ret)
		goto err_free;

	platform_set_drvdata(pdev, ndev);
	ret = register_netdev(ndev);
	if (ret)
		goto err_free;

	dev_info(&pdev->dev,
		 "Lichuang-G1 USB CDC-ECM Virtual NIC registered (%s, MAC %pM, st=0x%08x)\n",
		 ndev->name, ndev->dev_addr, readl(priv->base + REG_STATUS));
	return 0;

err_free:
	free_netdev(ndev);
	return ret;
}

static int g1_usbnet_remove(struct platform_device *pdev)
{
	struct net_device *ndev = platform_get_drvdata(pdev);

	unregister_netdev(ndev);
	free_netdev(ndev);
	return 0;
}

static const struct of_device_id g1_usbnet_of_match[] = {
	{ .compatible = "lichuang,g1-usbnet" },
	{ }
};
MODULE_DEVICE_TABLE(of, g1_usbnet_of_match);

static struct platform_driver g1_usbnet_driver = {
	.probe  = g1_usbnet_probe,
	.remove = g1_usbnet_remove,
	.driver = {
		.name           = "g1-usbnet",
		.of_match_table = g1_usbnet_of_match,
	},
};

module_platform_driver(g1_usbnet_driver);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Lichuang-G1 FPGA USB CDC-ECM Virtual Ethernet Driver");
