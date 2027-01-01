#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

flavor=${1:?Pass nor or ram}
dest=${2:?Pass the output directory}
target=bin/targets/qualcommax/ipq50xx
prefix=openwrt-qualcommax-ipq50xx-vnpt_ew30sx
# firewall4 requires the concrete nftables-json package. nftables is just
# the name provided by that package, not a manifest entry.
required=(apk-mbedtls dnsmasq dropbear firewall4 nftables-json odhcp6c odhcpd-ipv6only
	ppp-mod-pppoe kmod-qca-nss-drv-pppoe kmod-ath11k-ahb kmod-gpio-button-hotplug kmod-leds-gpio
	ath11k-firmware-ipq5018-qcn6122 nss-tools-dwmac nss-firmware-ipq50xx
	squashfs-tools-unsquashfs wpad-mbedtls)
case "$flavor" in
nor)
	images=("$prefix-nor-squashfs-kernel.itb" "$prefix-nor-squashfs-rootfs.squashfs" "$prefix-nor-squashfs-sysupgrade.bin")
	required+=(luci-ssl uhttpd luci-app-nss luci-app-sqm nssinfo sqm-scripts-nss)
	;;
ram)
	images=("$prefix-initramfs-uImage.itb")
	;;
*) exit 2 ;;
esac

mkdir -p "$dest"/{firmware,apk}
warnings="$dest/firmware/$flavor-verification-warnings.txt"
rm -f "$warnings"
warn() {
	printf '::warning::%s: %s\n' "$flavor" "$1" >&2
	printf '%s\n' "$1" >>"$warnings"
}
for image in "${images[@]}"; do
	test -s "$target/$image"
	cp "$target/$image" "$dest/firmware/"
done
if [[ "$flavor" == nor ]]; then
	(( $(stat -c %s "$target/${images[0]}") <= 5 * 1024 * 1024 )) || warn 'kernel exceeds 5 MiB'
	(( $(stat -c %s "$target/${images[1]}") <= 19968 * 1024 )) || warn 'rootfs exceeds 19968 KiB'
	combined="$target/${images[2]}"
	cmp -n "$(stat -c %s "$target/${images[0]}")" "$target/${images[0]}" "$combined" || warn 'sysupgrade kernel mismatch'
	cmp -n "$(stat -c %s "$target/${images[1]}")" "$target/${images[1]}" "$combined" 0 5242880 || warn 'sysupgrade rootfs mismatch'
	staging_dir/host/bin/fwtool -i - "$combined" | python3 -c 'import json,sys; assert json.load(sys.stdin)["supported_devices"] == ["vnpt,ew30sx"]' || warn 'invalid sysupgrade metadata'
	python3 - "$combined" <<'PY' || warn 'invalid sysupgrade layout'
import pathlib, sys
image = pathlib.Path(sys.argv[1]).read_bytes()
assert image[:4] == bytes.fromhex('d00dfeed') and b'config@mp02.1' in image[:5242880]
assert image[5242880:5242884] == b'hsqs'
assert 40 < int.from_bytes(image[4:8], 'big') <= 5242880
used = int.from_bytes(image[5242920:5242928], 'little')
marker = len(image) // 65536 * 65536
assert used > 96 and 5242880 + (used + 65535) // 65536 * 65536 == marker
assert len(image) <= 25690112 and image[marker:marker+4] == bytes.fromhex('deadc0de')
PY
fi

# The target-level manifest omits profile-only packages. CI builds one profile
# per clean checkout, so the single assembled device rootfs is authoritative.
shopt -s nullglob
roots=(build_dir/target-*/linux-qualcommax_ipq50xx/target-dir-*/)
kconfigs=(build_dir/target-*/linux-qualcommax_ipq50xx/linux-*/.config)
if [[ ${#kconfigs[@]} == 1 ]]; then
	for sym in DWMAC_IPQ5018 NET_DSA_QCA8K SPI_QUP MTD_SPI_NOR MTD_SPLIT_SQUASHFS_ROOT \
		QCOM_Q6V5_WCSS_SEC QCOM_TSENS QCOM_WDT SQUASHFS_XZ JFFS2_FS LEDS_TRIGGER_NETDEV; do
		grep -qxF "CONFIG_$sym=y" "${kconfigs[0]}" || warn "missing kernel config: $sym"
	done
	cp "${kconfigs[0]}" "$dest/firmware/kernel.config"
else
	warn "expected one kernel config, found ${#kconfigs[@]}"
fi

manifest="$dest/firmware/$flavor.manifest"
if [[ ${#roots[@]} != 1 ]]; then
	warn "expected one device rootfs, found ${#roots[@]}; skipping package checks"
elif staging_dir/host/bin/apk --root "${roots[0]}" --no-logfile \
	list --quiet --manifest --no-network --repositories-file /dev/null |
	sort | sed 's/ / - /' >"$manifest" && [[ -s "$manifest" ]]; then
	for pkg in "${required[@]}"; do
		awk -v pkg="$pkg" '$1 == pkg && $2 == "-" { found = 1 } END { exit !found }' "$manifest" ||
			warn "missing image package: $pkg"
	done
	if grep -q '^wpad-basic-mbedtls - ' "$manifest"; then
		warn 'unexpected basic wpad variant'
	fi
else
	rm -f "$manifest"
	warn 'could not generate device manifest; skipping package checks'
fi
while IFS= read -r pkg; do
	compgen -G "$target/packages/$pkg-*.apk" >/dev/null ||
		warn "missing signed package: $pkg"
done < <(sed -nE 's/^CONFIG_PACKAGE_(kmod-[^=]+)=m$/\1/p' ../.github/ci/ew30sx.config)

cp "$target"/{config,feeds,version}.buildinfo "$dest/firmware/"
printf 'wrapper=%s\nopenwrt=%s\nprofile=%s\n' \
	"$(git -C .. rev-parse HEAD)" "$(git rev-parse HEAD)" "$flavor" >"$dest/firmware/source.txt"
(cd "$dest/firmware" && sha256sum -- "${images[@]}" >sha256sums)

test -s "$target/packages/packages.adb"
mkdir -p "$dest/apk/target"
cp "$target"/packages/{packages.adb,*.apk} "$dest/apk/target/"
test -s public-key.pem
cp public-key.pem "$dest/apk/"
