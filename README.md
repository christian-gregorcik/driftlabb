# driftlabb

[![CI](https://github.com/christian-gregorcik/driftlabb/actions/workflows/ci.yml/badge.svg)](https://github.com/christian-gregorcik/driftlabb/actions/workflows/ci.yml)

En liten tjänst och allt runt omkring som behövs för att köra den i drift:
container, Kubernetes, Helm, härdad Linuxserver med Ansible, backup med
återställning, övervakning med larm och CI som testar allt på riktigt.

Själva tjänsten är medvetet enkel (en anteckningstjänst i Python med bara
standardbiblioteket). Poängen är driften runt den.

## Innehåll

| Del | Vad | Hur det testas |
|---|---|---|
| `app/` | HTTP-tjänst med `/healthz`, `/readyz`, `/metrics` (Prometheus-format) och ett litet REST-API. Atomiska skrivningar till disk, storleksgräns på anrop, validerade nycklar. | 13 pytest-tester |
| `Dockerfile` | Kör som egen användare (uid 10001), inget skal, healthcheck. | byggs och körs i CI |
| `helm/driftlabb` | Deployment med `runAsNonRoot`, `readOnlyRootFilesystem`, alla capabilities borttagna, seccomp, probes, resursgränser, PVC, NetworkPolicy (in- och utgående) och PDB vid flera repliker. | `helm lint`, `kubeconform -strict`, e2e i kind |
| `scripts/e2e.sh` | Startar ett kind-kluster med Calico, installerar diagrammet i en namnrymd som kräver Pod Security-nivån *restricted* och kontrollerar att anrop fungerar, att data överlever att podden tas bort, att en podd utan rätt etikett stoppas av nätverkspolicyn, att processen kör som uid 10001 och att rotfilsystemet är skrivskyddat. | GitHub Actions |
| `ansible/` | Fungerar på både Ubuntu/Debian och RHEL/Rocky Linux. Två roller. `bas`: adminanvändare med nyckel, sshd utan root och lösenord, nftables-brandvägg med standard *drop*, sysctl-härdning, automatiska säkerhetsuppdateringar (unattended-upgrades respektive dnf-automatic), journald-gräns. `app`: tjänsten som systemd-enhet i sandlåda (`ProtectSystem=strict`, inga capabilities m.m.) och backup varje natt via systemd-timer. | `scripts/ansible-test.sh` kör playbooken över SSH mot en container med systemd, både Ubuntu 24.04 och Rocky Linux 9 (i CI bara Ubuntu, se kommentaren i `ci.yml`), kör den igen och kräver `changed=0`, och kontrollerar sedan att root är utelåst, att lösenord är avstängt, att tjänsten kör som rätt användare och att backupen fungerar. `ansible-lint` med profilen *production*. |
| `scripts/backup.sh`, `restore.sh` | Tidsstämplade tar.gz med SHA-256, gallring, återställning som kontrollerar summan och byter katalog atomiskt. | `tests/backup_test.sh`: rundtur, gallring, skadat arkiv vägras och målet lämnas orört |
| `monitoring/` | Larmregler: tjänsten nere, mer än 5 % serverfel, omstart. | `promtool test rules` med testserier som ska och inte ska larma |
| `.github/workflows/ci.yml` | Fyra jobb: lint och enhetstester, Helm, Ansible mot container, e2e i kind. | – |

## Köra lokalt

```sh
make test        # lint, enhetstester och Ansible mot container (kräver Docker)
make e2e         # hela kedjan i ett kind-kluster
```

Mot en riktig server:

```sh
cd ansible
ansible-playbook -i inventory/exempel.ini site.yml
```

## Val och avvägningar

- **En skrivare.** Tjänsten sparar i en fil, så Deployment använder `Recreate`
  och en `ReadWriteOnce`-volym. Fler repliker skulle kräva en riktig databas.
- **Root stängs ute.** Första körningen sker som root, sedan bara som
  adminanvändaren med nyckel. Testet kör därför playbooken två gånger med
  olika användare, precis som det blir i verkligheten.
- **Brandväggen valideras innan den skrivs** (`nft -c`) och sshd-inställningen
  likaså (`sshd -t`), så ett skrivfel låser inte ute någon.
