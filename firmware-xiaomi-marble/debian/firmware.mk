# SPDX-License-Identifier: BSD-3-Clause
# Shared by the Release package and the on-device installer.
FW     = /usr/lib/firmware
MARBLE = $(FW)/qcom/sm8475/xiaomi/marble

.PHONY: topology check-topology stage

# Signed firmware stays byte-for-byte identical. Only the ALSA DSP graph is
# compiled on the host, adding the missing WCD9385 RX0 playback backend.
topology:
	alsatplg -d generic/SM8475-Xiaomi-Marble-tplg.bin -o debian/topology-base.conf
	python3 $(TOOLS)/topology/add-wcd-playback.py debian/topology-base.conf \
		$(TOOLS)/topology/headphone-backend.conf debian/topology-headset.conf \
		generic/SM8475-Xiaomi-Marble-tplg.bin
	alsatplg -c debian/topology-headset.conf -o debian/SM8475-Xiaomi-Marble-tplg.bin

check-topology:
	alsatplg -d debian/SM8475-Xiaomi-Marble-tplg.bin -o debian/topology-verified.conf
	grep -q 'RX_CODEC_DMA_RX_0 Audio Mixer' debian/topology-verified.conf
	grep -q 'TERTIARY_TDM_RX_0 Audio Mixer' debian/topology-verified.conf
	grep -q 'TX_CODEC_DMA_TX_3' debian/topology-verified.conf

stage:
	install -Dm644 marble/a730_zap.mbn \
		marble/adsp2.* marble/adspr.jsn marble/adspua.jsn \
		marble/battmgr.jsn marble/cdspr.jsn marble/aw88261_acf.bin \
		-t $(DEST)$(MARBLE)
	install -Dm644 marble/modem.* marble/modemr.jsn marble/ipa_fws.* \
		-t $(DEST)$(MARBLE)
	cp -a marble/modem_pr $(DEST)$(MARBLE)/
	install -Dm644 marble/slpi2.* marble/slpir.jsn marble/slpius.jsn \
		-t $(DEST)$(MARBLE)
	install -Dm644 marble/cdsp.* \
		-t $(DEST)$(MARBLE)

	install -Dm644 generic/qcom/a730_sqe.fw generic/qcom/gmu_gen70000.bin \
		-t $(DEST)$(FW)/qcom
	install -Dm644 generic/qcom/vpu/* -t $(DEST)$(FW)/qcom/vpu
	install -Dm644 debian/SM8475-Xiaomi-Marble-tplg.bin \
		-t $(DEST)$(FW)/qcom/sm8450

	# btqca wants qca/wcnhpbtfw21.tlv on WCN6855, upstream only ships the
	# qca/hp* name. Keep the "hp" -> wcnhpbtfw21.tlv, not wcnbtfw21.tlv.
	install -Dm644 generic/qca/hp* -t $(DEST)$(FW)/qca
	for f in $(DEST)$(FW)/qca/hp*; do \
		ln -sf "$${f##*/}" "$${f%/*}/wcn$${f##*/}"; \
	done

	mkdir -p $(DEST)$(FW)/ath11k
	cp -a generic/ath11k/WCN6855 $(DEST)$(FW)/ath11k/

	mkdir -p $(DEST)/usr/share/qcom
	cp -a hexagonfs $(DEST)/usr/share/qcom/
