#!/bin/sh
# install.sh: install simlink-gateway as a systemd service. Safe to run
# again: it never overwrites an existing configuration or secrets file, and
# it does not start or enable anything unless asked to.
#
#   sudo ./install.sh [-b PATH] [--udev] [--enable] [--dry-run]
#
#   -b, --binary PATH  the linux binary to install (default ./simlink-gateway)
#   --udev             also install the udev rule and its helper for the
#                      module's ports (/dev/ec20/at, /dev/ec20/pcm)
#   --enable           enable and (re)start the service
#   --dry-run          print what would be done
#
# What it does:
#   - creates the system user and group "simlink" (no login, no home)
#   - installs /usr/local/bin/simlink-gateway and the systemd unit
#   - creates /etc/simlink-gateway (root:simlink 0750) with config.json and
#     secrets.env from the examples, only if they do not exist yet
#   - with --udev: /etc/udev/rules.d/99-simlink-ec20.rules,
#     /usr/local/libexec/simlink-ec20-dev and /etc/default/simlink-ec20
set -eu

here=$(cd "$(dirname "$0")" && pwd)
binary=./simlink-gateway
udev=0
enable=0
dry=0
user=simlink

while [ $# -gt 0 ]; do
	case $1 in
	-b | --binary) binary=$2; shift 2 ;;
	--udev) udev=1; shift ;;
	--enable) enable=1; shift ;;
	--dry-run) dry=1; shift ;;
	-h | --help) sed -n '2,20p' "$0"; exit 0 ;;
	*) echo "unknown option: $1" >&2; exit 2 ;;
	esac
done

run() {
	echo "+ $*"
	[ "$dry" -eq 1 ] || "$@"
}

if [ "$dry" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
	echo "run as root (or with --dry-run)" >&2
	exit 1
fi
if [ ! -f "$binary" ]; then
	echo "binary not found: $binary (build it with GOOS=linux go build ./cmd/simlink-gateway)" >&2
	exit 1
fi

if ! getent group "$user" >/dev/null 2>&1; then
	run groupadd --system "$user"
fi
if ! getent passwd "$user" >/dev/null 2>&1; then
	run useradd --system --gid "$user" --no-create-home --home-dir /var/lib/simlink-gateway \
		--shell /usr/sbin/nologin --comment "Simlink gateway" "$user"
fi

run install -m 0755 "$binary" /usr/local/bin/simlink-gateway
run install -m 0644 "$here/simlink-gateway.service" /etc/systemd/system/simlink-gateway.service

run install -d -m 0750 -o root -g "$user" /etc/simlink-gateway
if [ ! -e /etc/simlink-gateway/config.json ]; then
	run install -m 0640 -o root -g "$user" "$here/config.example.json" /etc/simlink-gateway/config.json
else
	echo "keeping /etc/simlink-gateway/config.json"
fi
if [ ! -e /etc/simlink-gateway/secrets.env ]; then
	run install -m 0600 -o root -g root "$here/secrets.env.example" /etc/simlink-gateway/secrets.env
else
	echo "keeping /etc/simlink-gateway/secrets.env"
fi

if [ "$udev" -eq 1 ]; then
	run install -d -m 0755 /usr/local/libexec
	run install -m 0755 "$here/simlink-ec20-dev" /usr/local/libexec/simlink-ec20-dev
	run install -m 0644 "$here/99-simlink-ec20.rules" /etc/udev/rules.d/99-simlink-ec20.rules
	if [ ! -e /etc/default/simlink-ec20 ]; then
		run install -m 0644 "$here/simlink-ec20.default.example" /etc/default/simlink-ec20
	else
		echo "keeping /etc/default/simlink-ec20"
	fi
	run udevadm control --reload
	run udevadm trigger --subsystem-match=tty --subsystem-match=usbmisc --action=add
fi

run systemctl daemon-reload
if [ "$enable" -eq 1 ]; then
	run systemctl enable simlink-gateway.service
	run systemctl restart simlink-gateway.service
else
	cat <<MSG

Installed, not started. Next:
  1. edit /etc/simlink-gateway/config.json and /etc/simlink-gateway/secrets.env
  2. put the APNs key at the path in config.json (chmod 0640, group $user)
  3. check the configuration with the service's environment (secrets.env is
     root's to read, so it is loaded as root before switching to $user):
     sudo sh -c 'set -a; . /etc/simlink-gateway/secrets.env; set +a; exec runuser -u $user -- /usr/local/bin/simlink-gateway run -config /etc/simlink-gateway/config.json -check'
  4. sudo systemctl enable --now simlink-gateway
  5. sudo -u $user simlink-gateway pair -config /etc/simlink-gateway/config.json
MSG
fi
