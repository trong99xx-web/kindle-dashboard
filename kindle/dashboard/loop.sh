#!/bin/sh
# Vòng lặp dashboard: bật Wi-Fi → tải PNG → hiển thị bằng eips → tắt Wi-Fi → ngủ (RTC) → lặp lại.
# Được chạy nền bởi documents/Dashboard.sh. Thoát: chạm màn hình 2–3 lần, hoặc bấm nút nguồn khi máy đang ngủ (dự phòng: giữ ~40 giây để khởi động lại).
# Cách tắt giao diện, đánh thức bằng RTC dựa theo usetrmnl/trmnl-kindle (MIT).

DIR="${DASH_DIR:-/mnt/us/dashboard}"
LOG="$DIR/log.txt"
IMG="/tmp/dashboard.png"
. "$DIR/config.sh"

log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
  # giữ log nhỏ
  if [ "$(wc -c < "$LOG")" -gt 200000 ]; then tail -n 300 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; fi
}

GOV=/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor

# Trả CPU về chế độ bình thường (không để kẹt ở powersave làm Kindle chậm)
restore_cpu() {
  avail=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null)
  for g in "$ORIG_GOV" ondemand interactive conservative performance; do
    [ -n "$g" ] && [ "$g" != powersave ] || continue
    case " $avail " in *" $g "*) echo "$g" > "$GOV" 2>/dev/null && return ;; esac
  done
  echo ondemand > "$GOV" 2>/dev/null
}

wifi() { lipc-set-prop com.lab126.cmd wirelessEnable "$1" 2>/dev/null; }

battery() {
  b=$(lipc-get-prop com.lab126.powerd battLevel 2>/dev/null)
  [ -n "$b" ] || b=$(lipc-get-prop com.lab126.powerd status 2>/dev/null | grep "Battery Level:" | cut -d: -f2 | tr -d '% ')
  echo "${b:-100}"
}

init() {
  log "=== Khởi động dashboard ==="
  # Tắt giao diện Kindle để icon trạng thái không vẽ đè lên ảnh và cho phép ngủ sâu.
  /etc/init.d/framework stop 2>/dev/null || {
    stop framework >/dev/null 2>&1 || initctl stop framework >/dev/null 2>&1
    stop lab126_gui >/dev/null 2>&1
  }
  initctl stop webreader >/dev/null 2>&1
  # Hạ CPU xuống mức tiết kiệm pin khi chạy dashboard (nhớ mức cũ để trả lại lúc thoát)
  ORIG_GOV=$(cat "$GOV" 2>/dev/null)
  { echo powersave > "$GOV"; } 2>/dev/null
  lipc-set-prop com.lab126.powerd preventScreenSaver 1 2>/dev/null
}

wait_net() {
  # chờ tối đa 45 giây đến khi có Internet
  i=0
  while [ $i -lt 45 ]; do
    curl -s -m 5 -o /dev/null -I "$IMAGE_URL" && return 0
    sleep 1
    i=$((i + 1))
  done
  return 1
}

fetch_and_show() {
  wifi 1
  if ! wait_net; then
    log "Không có mạng"
    wifi 0; sleep 15; wifi 1          # thử bật lại Wi-Fi một lần
    wait_net || { eips 1 1 "Khong co Wi-Fi - se thu lai sau"; return 1; }
  fi
  rm -f "$IMG"
  # thêm ?t=... để không bị bộ nhớ đệm CDN trả ảnh cũ
  curl -s -L -m 60 -o "$IMG" "$IMAGE_URL?t=$(date +%s)"
  if [ ! -s "$IMG" ]; then
    log "Tải ảnh thất bại"
    eips 1 1 "Tai anh that bai - se thu lai sau"
    return 1
  fi
  eips -c
  sleep 1
  eips -g "$IMG"
  b=$(battery)
  if [ "$b" -lt "${LOW_BATTERY:-15}" ] 2>/dev/null; then
    eips 1 1 "PIN YEU ${b}% - HAY SAC"
  fi
  log "Đã cập nhật (pin ${b}%)"
  return 0
}

sleep_secs() {
  mins=${INTERVAL_MIN:-30}
  [ "$mins" -ge 5 ] 2>/dev/null || mins=5
  h=$(date +%H | sed 's/^0//'); h=${h:-0}
  ns=${NIGHT_START:-23}; ne=${NIGHT_END:-6}
  if [ "$ns" != "$ne" ]; then
    night=0
    if [ "$ns" -gt "$ne" ]; then { [ "$h" -ge "$ns" ] || [ "$h" -lt "$ne" ]; } && night=1
    else { [ "$h" -ge "$ns" ] && [ "$h" -lt "$ne" ]; } && night=1; fi
    if [ $night -eq 1 ]; then
      # ngủ tới giờ NIGHT_END (tính theo giờ tròn)
      left=$(( (ne - h + 24) % 24 ))
      [ $left -eq 0 ] && left=24
      until_end=$(( left * 3600 - $(date +%M | sed 's/^0//;s/^$/0/') * 60 ))
      # NIGHT_INTERVAL_MIN > 0: ban đêm vẫn dậy làm mới mỗi N phút (không quá giờ NIGHT_END)
      nim=${NIGHT_INTERVAL_MIN:-0}
      if [ "$nim" -ge 5 ] 2>/dev/null && [ $(( nim * 60 )) -lt $until_end ]; then
        echo $(( nim * 60 ))
      else
        echo $until_end
      fi
      return
    fi
  fi
  echo $(( mins * 60 ))
}

go_to_sleep() {
  secs=$1
  [ "${WIFI_OFF_WHILE_SLEEP:-1}" = 1 ] && wifi 0
  log "Ngủ ${secs}s"
  RTC=/sys/class/rtc/rtc1
  [ -d "$RTC" ] || RTC=/sys/class/rtc/rtc0
  # chờ màn hình vẽ xong; trong 10 giây này chạm 2–3 lần cũng thoát được
  wait_awake $(( $(date +%s) + 10 ))
  [ -n "$DASH_ONCE" ] && exit 0
  wake_at=$(( $(date +%s) + secs ))
  # Đang sạc/cắm USB thì Kindle không ngủ sâu được → chờ thường
  if is_charging; then
    log "Đang sạc → chờ thường (không ngủ sâu)"
    wait_awake "$wake_at"
    return
  fi
  # đặt báo thức RTC rồi ngủ sâu
  t0=$(date +%s)
  if { echo 0 > "$RTC/wakealarm" &&
       echo "+${secs}" > "$RTC/wakealarm" &&
       echo mem > /sys/power/state; } 2>/dev/null; then
    now=$(date +%s)
    if [ $(( now - t0 )) -lt 20 ]; then
      # Quay về gần như ngay = ngủ sâu không thành công (không phải bấm nút) → chờ thường
      log "Ngủ sâu không được → chờ thường"
      echo 0 > "$RTC/wakealarm" 2>/dev/null
      wait_awake "$wake_at"
    elif [ "$now" -lt $(( wake_at - 60 )) ]; then
      # Đã ngủ thật rồi tỉnh sớm hơn giờ hẹn = có người bấm nút nguồn → thoát dashboard
      exit_dashboard
    fi
  else
    wait_awake "$wake_at"
  fi
}

is_charging() {
  [ "$(lipc-get-prop com.lab126.powerd isCharging 2>/dev/null)" = 1 ] && return 0
  for f in /sys/class/power_supply/*/status; do
    [ -r "$f" ] || continue
    case "$(cat "$f" 2>/dev/null)" in Charging|Full) return 0 ;; esac
  done
  return 1
}

# Đọc thô mọi thiết bị nhập (màn hình cảm ứng, nút) vào file tạm để đếm lần chạm
start_tap_watch() {
  stop_tap_watch
  for d in /dev/input/event*; do
    [ -e "$d" ] || continue
    cat "$d" > "/tmp/dash_tap.${d##*/}" 2>/dev/null &
    TAP_PIDS="$TAP_PIDS $!"
  done
}

stop_tap_watch() {
  [ -n "$TAP_PIDS" ] && kill $TAP_PIDS 2>/dev/null
  TAP_PIDS=
  rm -f /tmp/dash_tap.* 2>/dev/null
}

nap() { sleep 0.3 2>/dev/null || usleep 300000 2>/dev/null || sleep 1; }

# Chờ (không ngủ sâu) tới thời điểm $1.
# Chạm màn hình 2–3 lần liên tiếp (2 lần chạm cách nhau ≤ 3 giây) → thoát dashboard.
wait_awake() {
  until_ts=$1
  start_tap_watch
  last=0; active=0; prev_tap=0
  while [ "$(date +%s)" -lt "$until_ts" ]; do
    nap
    sz=$(cat /tmp/dash_tap.* 2>/dev/null | wc -c)
    if [ "$sz" -gt "$last" ]; then
      if [ "$active" = 0 ]; then      # bắt đầu một lần chạm mới
        now=$(date +%s)
        if [ "$prev_tap" -gt 0 ] && [ $(( now - prev_tap )) -le 3 ]; then
          exit_dashboard "Chạm màn hình nhiều lần"
        fi
        prev_tap=$now
      fi
      active=1
    else
      active=0
    fi
    last=$sz
  done
  stop_tap_watch
}

exit_dashboard() {
  stop_tap_watch
  log "${1:-Bấm nút nguồn} → thoát dashboard, bật lại giao diện Kindle"
  echo 0 > "$RTC/wakealarm" 2>/dev/null
  eips -c
  eips 1 1 "Dang thoat dashboard, cho chut..."
  restore_cpu
  lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null
  wifi 1
  /etc/init.d/framework start 2>/dev/null || {
    start lab126_gui >/dev/null 2>&1
    start framework >/dev/null 2>&1 || initctl start framework >/dev/null 2>&1
  }
  exit 0
}

init
while true; do
  if fetch_and_show; then
    go_to_sleep "$(sleep_secs)"
  else
    go_to_sleep 300   # lỗi thì 5 phút sau thử lại
  fi
done
