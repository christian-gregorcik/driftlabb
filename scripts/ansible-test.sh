#!/usr/bin/env bash
# Kör playbooken mot en container med systemd och sshd, precis som mot en
# riktig server: över SSH med nyckel. Kör den sedan en gång till och kräver
# noll ändringar (idempotens). Till sist kontrolleras resultatet.
#
#   scripts/ansible-test.sh               Ubuntu 24.04
#   DISTRO=rocky scripts/ansible-test.sh  Rocky Linux 9 (RHEL)
#
# EXTRA_CA=sökväg lägger till ett rotcertifikat i Rocky-containern, för den
# som sitter bakom en TLS-inspekterande proxy.
set -euo pipefail
cd "$(dirname "$0")/../ansible"

DISTRO=${DISTRO:-ubuntu}
PORT=${PORT:-2222}
NAME=driftlabb-test-$DISTRO

# BOOT_USER är kontot playbooken loggar in med första gången, som på en ny
# server: root på Ubuntu, och en vanlig användare med sudo på Rocky, så som
# Rockys molnavbilder levereras.
case "$DISTRO" in
  ubuntu) IMAGE=jrei/systemd-ubuntu:24.04; BOOT_USER=root ;;
  rocky)  IMAGE=rockylinux/rockylinux:9-ubi-init; BOOT_USER=rocky ;;
  *) echo "okänd DISTRO: $DISTRO" >&2; exit 2 ;;
esac

work=$(mktemp -d)
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

ssh_opts=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes
          -o ConnectTimeout=5 -i "$work/id" -p "$PORT")

fail() { echo "FEL: $*" >&2; exit 1; }
in_container() { docker exec "$NAME" bash -c "$1"; }

start_container() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --privileged --cgroupns=host \
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw -p "127.0.0.1:$PORT:22" "$IMAGE" >/dev/null
  if [[ -n "${EXTRA_CA:-}" && "$DISTRO" == rocky ]]; then
    docker cp "$EXTRA_CA" "$NAME:/etc/pki/ca-trust/source/anchors/extra.crt"
    in_container update-ca-trust
  fi
  # Under uppstarten ligger /run/nologin kvar, och då nekar PAM all inloggning.
  in_container 'timeout 90 systemctl is-system-running --wait >/dev/null 2>&1 || true'
}

# Startläget för en nyinstallerad server: sshd, python och ett startkonto som
# får logga in med nyckel.
prepare_fresh_server() {
  docker exec "$NAME" bash -c '
    set -e
    boot_user=$1
    if command -v apt-get >/dev/null; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq && apt-get install -y -qq openssh-server python3 sudo >/dev/null
      service=ssh
    else
      dnf -y -q install openssh-server python3 sudo >/dev/null
      service=sshd
    fi
    # Basavbilderna har ibland root med utgånget lösenord, och då nekar PAM
    # även nyckelinloggning. Kontot låses upp, fortfarande utan lösenord.
    usermod -p "*" root
    chage -I -1 -m 0 -M 99999 -E -1 -d "$(date +%F)" root
    install -d -m 700 /root/.ssh
    if [[ "$boot_user" != root ]]; then
      useradd -m "$boot_user" && usermod -p "*" "$boot_user"
      install -d -m 700 -o "$boot_user" -g "$boot_user" "/home/$boot_user/.ssh"
      echo "$boot_user ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/90-$boot_user"
      chmod 440 "/etc/sudoers.d/90-$boot_user"
    fi
    ssh-keygen -A >/dev/null
    systemctl enable --now "$service" >/dev/null 2>&1
    rm -f /run/nologin' _ "$BOOT_USER"

  local home=/root
  [[ "$BOOT_USER" != root ]] && home=/home/$BOOT_USER
  docker cp "$work/id.pub" "$NAME:$home/.ssh/authorized_keys"
  in_container "chown $BOOT_USER:$BOOT_USER $home/.ssh/authorized_keys"
}

# Vänta tills SSH faktiskt släpper in, i stället för att gissa en tid.
wait_for_ssh() {
  for _ in $(seq 1 30); do
    ssh "${ssh_opts[@]}" "$BOOT_USER@127.0.0.1" true 2>/dev/null && return 0
    in_container 'rm -f /run/nologin /etc/nologin'
    sleep 2
  done
  in_container 'journalctl --no-pager -u ssh -u sshd | tail -20' || true
  fail "SSH släpper inte in $BOOT_USER"
}

write_inventory() {
  cat > "$work/inv.ini" <<INV
[driftlabb]
test ansible_host=127.0.0.1 ansible_port=$PORT ansible_user=$1 ansible_ssh_private_key_file=$work/id ansible_ssh_common_args='-o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no'
[driftlabb:vars]
admin_pubkey_file=$work/id.pub
apply_sysctl=false
INV
}

run_playbook_twice() {
  echo "== första körningen, som $BOOT_USER"
  write_inventory "$BOOT_USER"
  ansible-playbook -i "$work/inv.ini" site.yml

  # Efter härdningen är root utelåst, så andra körningen går som adminanvändaren.
  echo "== andra körningen, som drift (ska inte ändra något)"
  write_inventory drift
  ansible-playbook -i "$work/inv.ini" site.yml | tee "$work/run2.log"
  grep -Eq 'changed=0 +unreachable=0 +failed=0' "$work/run2.log" || fail "playbooken är inte idempotent"
}

verify_server() {
  echo "== kontroller"
  ! ssh "${ssh_opts[@]}" root@127.0.0.1 true 2>/dev/null || fail "root kan logga in"
  ssh "${ssh_opts[@]}" drift@127.0.0.1 true || fail "adminanvändaren kan inte logga in"
  grep -qx 'passwordauthentication no' <<<"$(docker exec "$NAME" sshd -T)" || fail "lösenord tillåts"

  in_container 'systemctl is-active --quiet driftlabb' || fail "tjänsten kör inte"
  in_container 'systemctl is-enabled --quiet driftlabb-backup.timer' || fail "backup-timern saknas"
  local user
  # shellcheck disable=SC2016  # $(...) ska expanderas i containern, inte här
  user=$(in_container 'stat -c %U /proc/$(systemctl show -p MainPID --value driftlabb)')
  [[ "$user" == driftlabb ]] || fail "tjänsten kör som $user"

  in_container "curl -fsS -XPUT -d '{\"text\":\"ansible\"}' localhost:8080/api/notes/prov >/dev/null"
  in_container 'systemctl start driftlabb-backup.service'
  in_container 'ls /var/backups/driftlabb/backup-*.tar.gz >/dev/null' || fail "ingen backup skrevs"

  in_container 'nft -c -f /etc/nftables.conf 2>/dev/null || nft -c -f /etc/sysconfig/nftables.conf' \
    || fail "brandväggsreglerna går inte att läsa"
}

ssh-keygen -q -t ed25519 -N '' -f "$work/id"
start_container
prepare_fresh_server
wait_for_ssh
run_playbook_twice
verify_server
echo "OK: Ansible-testerna gick igenom ($DISTRO)"
