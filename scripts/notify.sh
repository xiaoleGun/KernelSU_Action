#!/usr/bin/env bash
# Send optional build notifications to Telegram and/or Discord.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MODE=${ENABLE_NOTIFICATIONS:-auto}

if [ "$MODE" = "false" ]; then
	info "notifications disabled (ENABLE_NOTIFICATIONS=false)"
	exit 0
fi

TG_TOKEN=${TG_BOT_TOKEN:-}
TG_CHAT=${TG_CHAT_ID:-}
TG_THREAD=${TG_THREAD_ID:-}
DISCORD_URL=${DISCORD_WEBHOOK_URL:-}

has_tg=false
has_discord=false
[ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] && has_tg=true
[ -n "$DISCORD_URL" ] && has_discord=true

if ! $has_tg && ! $has_discord; then
	if [ "$MODE" = "true" ]; then
		warn "ENABLE_NOTIFICATIONS=true but no TG_BOT_TOKEN/TG_CHAT_ID or DISCORD_WEBHOOK_URL provided"
	else
		info "no notification credentials configured; skipping"
	fi
	exit 0
fi

build_message() {
	cat <<EOF
KernelSU Action Build Complete
Device: ${DEVICE:-unknown} (${ARCH:-arm64})
Kernel: ${KERNEL_RELEASE:-${KERNEL_VERSION:-unknown}}
KernelSU: ${KSU_NAME:-none} (${KSU_VERSION_LABEL:-n/a})
SUSFS: ${SUSFS_VERSION:-disabled}
BBG: ${ENABLE_BBG:-false} | LXC: ${ENABLE_LXC:-false} | Docker: ${ENABLE_DOCKER:-false} | KPM: ${ENABLE_KPM:-false}
Build Time: ${BUILD_TIME:-}
EOF
}

MSG=$(build_message)

if $has_tg; then
	group "Sending Telegram notification"
	zip_path=${AK3_ZIP_PATH:-}
	sent=false
	if [ -n "$zip_path" ] && [ -f "$zip_path" ]; then
		size_bytes=$(wc -c <"$zip_path" | tr -d '[:space:]')
		# Telegram bot API sendDocument limit is 50 MiB.
		if [ "$size_bytes" -le 52428800 ]; then
			tg_args=(
				-fsS --max-time 120
				-F "chat_id=${TG_CHAT}"
				-F "document=@${zip_path}"
				-F "caption=${MSG}"
			)
			[ -n "$TG_THREAD" ] && tg_args+=(-F "message_thread_id=${TG_THREAD}")
			if curl "${tg_args[@]}" "https://api.telegram.org/bot${TG_TOKEN}/sendDocument" >/dev/null; then
				ok "Telegram document notification sent"
				sent=true
			else
				warn "Telegram sendDocument failed; falling back to text message"
			fi
		else
			info "AnyKernel3 zip exceeds 50 MiB (${size_bytes} bytes); sending text notification only"
		fi
	fi

	if ! $sent; then
		tg_args=(
			-fsS --max-time 30
			--data-urlencode "chat_id=${TG_CHAT}"
			--data-urlencode "text=${MSG}"
		)
		[ -n "$TG_THREAD" ] && tg_args+=(--data-urlencode "message_thread_id=${TG_THREAD}")
		if curl "${tg_args[@]}" "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" >/dev/null; then
			ok "Telegram text notification sent"
		else
			warn "Telegram notification failed"
		fi
	fi
	endgroup
fi

if $has_discord; then
	group "Sending Discord notification"
	payload=$(python3 -c 'import json, sys; print(json.dumps({"content": sys.argv[1]}))' "$MSG")
	if curl -fsS --max-time 30 -H "Content-Type: application/json" -d "$payload" "$DISCORD_URL" >/dev/null; then
		ok "Discord notification sent"
	else
		warn "Discord notification failed"
	fi
	endgroup
fi
