#!/usr/bin/env bash
# Kör playbooken mot en container med systemd och sshd, precis som mot en
# riktig server: över SSH med nyckel. Kör den sedan en gång till och kräver
# noll ändringar (idempotens). Till sist kontrolleras resultatet.
# DISTRO=ubuntu (standard) testar Ubuntu 24.04, DISTRO=rocky testar Rocky Linux 9 (RHEL).
set -euo pipefail
cd "$(dirname "$0")/../ansible"

DISTRO=${DISTRO:-ubuntu}
NAME=driftlabb-test-$DISTRO
# BOOT_USER är kontot playbooken loggar in med första gången, som på en ny
# server: root på Ubuntu, och en vanlig användare med sudo på Rocky, precis som
# Rockys molnavbilder levereras (användaren rocky).
case "$DISTRO" in
  ubuntu) IMAGE=jrei/systemd-ubuntu:24.04; BOOT_USER=root ;;
  rocky)  IMAGE=rockylinux/rockylinux:9-ubi-init; BOOT_USER=rocky ;;
  *) echo "okänd DISTRO: $DISTRO" >&2; exit 2 ;;
esac
PORT=${PORT:-2222}
work=$(mktemp -d)
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

ssh-keygen -q -t ed25519 -N '' -f "$work/id"

docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --privileged --cgroupns=host \
  -v /sys/fs/cgroup:/sys/fs/cgroup:rw -p "127.0.0.1:$PORT:22" \
  "$IMAGE" >/dev/null
sleep 3

# Startläge: en nyinstallerad server där root får logga in med nyckel en gång.
# Bakom en TLS-inspekterande proxy behöver containern proxyns rotcertifikat.
if [[ -n "${EXTRA_CA:-}" && "$DISTRO" == rocky ]]; then
  docker cp "$EXTRA_CA" "$NAME:/etc/pki/ca-trust/source/anchors/extra.crt"
  docker exec "$NAME" update-ca-trust
fi
# Vänta tills systemd har startat klart. Under uppstarten ligger /run/nologin
# kvar, och då nekar PAM all inloggning (även root med nyckel).
docker exec "$NAME" bash -c 'timeout 90 systemctl is-system-running --wait >/dev/null 2>&1 || true'
docker exec "$NAME" bash -c '
  if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq openssh-server python3 sudo >/dev/null
    svc=ssh
  else
    dnf -y -q install openssh-server python3 sudo >/dev/null
    svc=sshd
    # GitHubs värdkärna har selinuxfs inbyggt, så libselinux i containern tror
    # att SELinux är på trots att det saknas både monterat selinuxfs och policy.
    # Då går pam_sepermit och pam_unix kontrollsteg via en hjälpare som nekar
    # alla inloggningar. Det är testcontainerns miljö, inte playbookens sak, så
    # kontrollsteget förenklas bara här. På en riktig RHEL-server ska det vara kvar.
    sed -i "s/^account[[:space:]]\+required[[:space:]]\+pam_sepermit.so/#&/" /etc/pam.d/sshd
    sed -i "s/^account[[:space:]]\+required[[:space:]]\+pam_unix.so/account     required      pam_permit.so/" /etc/pam.d/password-auth
  fi
  # Vissa basavbilder har root med utgånget lösenord, vilket får PAM att neka
  # även nyckelinloggning. Lås upp kontot (fortfarande utan lösenord).
  usermod -p "*" root && chage -I -1 -m 0 -M 99999 -E -1 -d "$(date +%F)" root
  mkdir -p /root/.ssh && chmod 700 /root/.ssh
  if [[ "$1" != root ]]; then
    useradd -m "$1" && usermod -p "*" "$1"
    install -d -m 700 -o "$1" -g "$1" "/home/$1/.ssh"
    echo "$1 ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/90-$1" && chmod 440 "/etc/sudoers.d/90-$1"
  fi
  ssh-keygen -A >/dev/null
  systemctl enable --now $svc >/dev/null 2>&1
  systemctl start systemd-user-sessions >/dev/null 2>&1 || true
  rm -f /run/nologin' _ "$BOOT_USER"
docker cp "$work/id.pub" "$NAME:/root/.ssh/authorized_keys"
docker exec "$NAME" chown root:root /root/.ssh/authorized_keys
if [[ "$BOOT_USER" != root ]]; then
  docker cp "$work/id.pub" "$NAME:/home/$BOOT_USER/.ssh/authorized_keys"
  docker exec "$NAME" chown "$BOOT_USER:$BOOT_USER" "/home/$BOOT_USER/.ssh/authorized_keys"
fi

# Vänta tills SSH faktiskt släpper in oss, i stället för att gissa en tid.
ssh_opts=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=5 -i "$work/id" -p "$PORT")
for i in $(seq 1 30); do
  ssh "${ssh_opts[@]}" "$BOOT_USER@127.0.0.1" true 2>/dev/null && break
  # Om uppstarten skapade /run/nologin igen tas den bort här.
  docker exec "$NAME" rm -f /run/nologin /etc/nologin
  if [[ $i == 30 ]]; then
    echo "FEL: SSH svarar inte"
    # Skrivs som ::warning:: så att det syns under Annotations i GitHub Actions.
    # En extra sshd i felsökningsläge visar vilken PAM-modul som nekar.
    docker exec -d "$NAME" /usr/sbin/sshd -d -p 2299 -E /tmp/sshd-debug.log
    sleep 1
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")
    ssh "${ssh_opts[@]/$PORT/2299}" "$BOOT_USER@$ip" true 2>/dev/null || true
    docker exec "$NAME" bash -c 'grep -iE "pam|account|selinux|denied|fatal" /tmp/sshd-debug.log | tail -20; getenforce 2>&1; ls /sys/fs/selinux 2>&1 | head -2; cat /etc/security/sepermit.conf 2>/dev/null | grep -v "^#"; grep -v "^#" /etc/pam.d/password-auth' | tr -d '\r' | tr '\n' '|' | sed 's/^/::warning::/'; echo
    exit 1
  fi
  sleep 2
done

cat > "$work/inv.ini" <<INV
[driftlabb]
test ansible_host=127.0.0.1 ansible_port=$PORT ansible_user=$BOOT_USER ansible_ssh_private_key_file=$work/id ansible_ssh_common_args='-o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no'
[driftlabb:vars]
admin_pubkey_file=$work/id.pub
apply_sysctl=false
INV

echo "== första körningen"
ansible-playbook -i "$work/inv.ini" site.yml

# Efter härdningen är root utelåst (och startkontot inte längre behövs), så andra körningen går som adminanvändaren.
sed -i "s/ansible_user=$BOOT_USER/ansible_user=drift/" "$work/inv.ini"
echo "== andra körningen (ska inte ändra något)"
ansible-playbook -i "$work/inv.ini" site.yml | tee "$work/run2.log"
grep -Eq 'changed=0 +unreachable=0 +failed=0' "$work/run2.log" || { echo "FEL: inte idempotent"; exit 1; }

echo "== kontroller"
if ssh "${ssh_opts[@]}" root@127.0.0.1 true 2>/dev/null; then echo "FEL: root kan logga in"; exit 1; fi
ssh "${ssh_opts[@]}" drift@127.0.0.1 true || { echo "FEL: admin kan inte logga in"; exit 1; }
grep -qx 'passwordauthentication no' <<<"$(docker exec "$NAME" sshd -T)" || { echo "FEL: lösenord tillåts"; exit 1; }
docker exec "$NAME" systemctl is-active --quiet driftlabb || { echo "FEL: tjänsten kör inte"; exit 1; }
docker exec "$NAME" systemctl is-enabled --quiet driftlabb-backup.timer || { echo "FEL: timern saknas"; exit 1; }
docker exec "$NAME" bash -c "curl -fsS -XPUT -d '{\"text\":\"ansible\"}' localhost:8080/api/notes/prov >/dev/null"
docker exec "$NAME" systemctl start driftlabb-backup.service
docker exec "$NAME" bash -c 'ls /var/backups/driftlabb/backup-*.tar.gz >/dev/null' || { echo "FEL: ingen backup"; exit 1; }
user=$(docker exec "$NAME" bash -c 'stat -c %U /proc/$(systemctl show -p MainPID --value driftlabb)')
[[ "$user" == driftlabb ]] || { echo "FEL: tjänsten kör som $user"; exit 1; }
docker exec "$NAME" bash -c 'nft -c -f /etc/nftables.conf 2>/dev/null || nft -c -f /etc/sysconfig/nftables.conf' || { echo "FEL: brandväggsreglerna går inte att läsa"; exit 1; }
echo "OK: Ansible-testerna gick igenom ($DISTRO)"
