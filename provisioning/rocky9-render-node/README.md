# Render node provisioning - Rocky Linux 9

## Description

Zet een kale Rocky Linux 9 installatie om in een werkende Nuke render node
voor Flow Postproduction, en rolt diezelfde installatie parallel uit over de
rest van de farm.

Drie scripts:

| Script | Draait op | Doet |
| --- | --- | --- |
| `install-render-node.sh` | de node zelf, als root | installeert en configureert alles |
| `verify-node.sh` | de node zelf, als root | health check, wijzigt niets |
| `rollout.sh` | je werkstation | kopieert en draait het bovenstaande op N nodes tegelijk |

De installer werkt in fases en draait werk dat niet van elkaar afhangt
parallel. `dnf` zit bewust in een enkele job (dnf heeft een globale lock,
parallelle dnf-processen staan alleen maar op elkaar te wachten), maar het
ophalen van de Nuke- en Deadline-installers, het aanmaken van het
service-account en later de storage-, auth-, Nuke- en Python-fases lopen
naast elkaar. Binnen `dnf` staat `max_parallel_downloads=10`.

```
base       [ dnf-pakketten | installers downloaden | render-user ]  parallel
           [ chrony | firewalld ]                                   parallel
storage/auth   [ mounts | AD join ]                                 parallel
nuke/python    [ Nuke installeren | venv + pip ]                    parallel
deadline       (wacht op storage: heeft de repository-mount nodig)
monitoring/tuning                                                   parallel
```

## Wat er geinstalleerd wordt

**Basis en diagnostiek**
`curl wget rsync git jq tar unzip vim tmux screen htop iotop-c ncdu tree
lsof strace tcpdump sysstat smartmontools numactl hwloc pciutils dmidecode
bind-utils net-tools iproute firewalld chrony tuned logrotate` en de rest van
het gebruikelijke gereedschap. Zonder dit sta je bij het eerste probleem op
een node zonder middelen.

**Nuke runtime libs** - de reden dat een kale Rocky 9 Nuke niet start. Ook
`nuke -t` laadt een deel van de Qt/X-stack:
X11/xcb (`libX11 libXext libXi libXrandr libXrender libXcursor libXinerama
libXtst libXScrnSaver libXcomposite libXdamage libXt libSM libICE xcb-util-*
libxkbcommon*`), GL (`mesa-libGL mesa-libGLU mesa-libEGL mesa-dri-drivers
libglvnd-*`), fonts (`fontconfig freetype dejavu-* liberation-* urw-base35`),
Qt-afhankelijkheden (`nss nspr cups-libs atk at-spi2-* gtk3`), audio
(`alsa-lib pulseaudio-libs`), image libs (`libjpeg-turbo libpng libtiff
giflib expat`), plus `ncurses-compat-libs` en `libnsl` voor oudere Foundry
builds. `xorg-x11-server-Xvfb` zit erbij voor tools die alsnog een display
eisen.

**Storage** - `nfs-utils rpcbind autofs cifs-utils`. Mounts komen uit
`NFS_MOUNTS` in de config en gaan als `x-systemd.automount` in `/etc/fstab`,
zodat een tijdelijk onbereikbare NAS de boot niet blokkeert.

**Auth** - `sssd sssd-ad realmd adcli oddjob-mkhomedir krb5-workstation
authselect`. Domain join met korte usernames en `fallback_homedir=/home/%u`,
want Deadline en Nuke gaan slecht om met `user@domein` in paden. Daarnaast
altijd een lokaal service-account (`render`, standaard UID/GID 4000) met op
elke node hetzelfde nummer - anders krijg je permissieproblemen op renders
die door een andere node zijn weggeschreven.

**Nuke** - tarball van de software-share, unattended geinstalleerd naar
`/opt/Nuke<versie>`, met een symlink `/opt/nuke-current` zodat pipeline-paden
en Deadline-plugins een upgrade overleven. Foundry RLM licensing via
`foundry_LICENSE` in `/etc/profile.d/flow-render-node.sh` en in
`/etc/flow/render-node.env` (dat tweede omdat de Deadline-daemon
`/etc/profile.d` niet altijd leest - een klassieke bron van "werkt
interactief, faalt op de farm").

**Deadline 10** - client unattended geinstalleerd, launcher als systemd
service onder het render-account, connectie naar de repository (direct
mount) of via een Remote Connection Server.

**Python 3.11** - de werk-Python op deze nodes, en dezelfde versie die Nuke
15-17 intern draait (VFX Reference Platform CY2024-CY2026), zodat
pipeline-code ongewijzigd draait in `nuke -t` en standalone. Rocky 9 levert
zelf 3.9; 3.11 komt uit de AppStream als `python3.11` en krijgt een venv op
`/opt/flow/venv` met de pakketten uit `requirements.txt`.

`python` en `python3` wijzen op de node naar die venv via symlinks in
`/usr/local/bin`. Dat pad staat op RHEL/Rocky voor `/usr/bin` in de default
PATH van zowel logins als systemd services, dus ook Deadline-jobs pakken
vanzelf 3.11 op, zonder dat elk script het volledige venv-pad hoeft te
kennen.

Wat bewust *niet* gebeurt: `/usr/bin/python3` blijft de systeem-Python 3.9.
`dnf` en een reeks RHEL-tools hebben `#!/usr/bin/python3` hardcoded in hun
shebang. Die symlink omzetten of `alternatives --set python3` gebruiken
sloopt `dnf`, en dan sta je op een node die je niet meer kunt repareren
zonder rescue. `verify-node.sh` controleert beide kanten: dat `python3`
3.11 is en dat `/usr/bin/python3` nog 3.9 is met een werkende dnf-module.

Zet `PYTHON_SET_DEFAULT="false"` als jullie liever overal expliciet
`$FLOW_PYTHON` aanroepen.

**Monitoring** - `node_exporter` op poort 9100, alleen open voor
`MONITORING_ALLOW_CIDR`. Journald op persistent met 2G retentie, zodat je
een nacht renderen kunt terugkijken.

**Tuning** - `nofile 65535` (Nuke met veel Read-nodes tikt 1024 zo aan),
sysctl voor swappiness en TCP-buffers richting de NAS, tuned-profiel
`throughput-performance`, en `multi-user.target` als default (geen GUI op
een render node).

## Requirements

- Rocky Linux 9 minimal install op elke node (het script weigert Rocky 10
  en andere distributies).
- Root/sudo op de nodes en key-based SSH vanaf de machine waar je
  `rollout.sh` draait.
- Minimaal 20 GB vrij op `/opt`.
- Een share met de installers erop: de Nuke Linux tarball en de
  Deadline Client `.run`. Foundry en Thinkbox distribueren die achter een
  login, dus die zet je zelf eenmalig op de NAS.
- Netwerk naar: de licentieserver (RLM), de Deadline repository of RCS, de
  NAS, en een DNS/NTP-bron.

## Installation

### 1. Config invullen

```bash
cd provisioning/rocky9-render-node
cp node-config.env.example node-config.env
chmod 600 node-config.env
$EDITOR node-config.env
```

`node-config.env` bevat wachtwoorden (AD join, SMB, Deadline
certificaat) en staat daarom in `.gitignore`. Hetzelfde geldt voor
`nodes.txt`, met interne hostnames.

```bash
cp nodes.txt.example nodes.txt
$EDITOR nodes.txt
```

### 2. Dry run

Altijd eerst. Dry run betekent hier: elk commando dat het systeem zou
wijzigen wordt geprint in plaats van uitgevoerd, en elk configbestand dat
geschreven zou worden wordt gemeld. Er wordt niets geinstalleerd, gemount
of gejoined.

```bash
# lokaal op een enkele node
sudo ./install-render-node.sh --config node-config.env --dry-run

# of over de hele lijst heen
./rollout.sh --nodes nodes.txt --dry-run
```

### 3. Een node echt doen

```bash
sudo ./install-render-node.sh --config node-config.env
sudo ./verify-node.sh --config node-config.env
```

Reboot daarna een keer: `limits.conf`, sysctl en eventuele kernel-updates
zijn pas na een reboot volledig actief. Draai `verify-node.sh` daarna
opnieuw en zet de node in Deadline in de juiste group/pool.

### 4. De andere acht

Pas als node 1 groen is:

```bash
./rollout.sh --nodes nodes.txt --parallel 4
```

Vier tegelijk is een bewuste keuze: negen nodes die gelijktijdig een
volledige `dnf upgrade` en een Nuke-tarball van dezelfde NAS trekken, leggen
je share plat. Elke node schrijft naar `logs/<timestamp>/<hostname>.log`, en
aan het eind krijg je een overzicht van wat wel en niet gelukt is.

Handige varianten:

```bash
./rollout.sh --nodes nodes.txt --verify-only          # alleen health check
./rollout.sh --nodes nodes.txt --args "--only nuke"   # alleen Nuke opnieuw
./rollout.sh --nodes nodes.txt --args "--skip auth"   # AD overslaan
```

Fases: `base storage auth nuke deadline python monitoring tuning`.

## Idempotentie

Alle stappen controleren eerst of het werk al gedaan is: bestaande user,
bestaande domain join, bestaande Nuke-installatie, bestaande venv,
bestaande fstab-regels. Het script twee keer draaien is veilig en is ook de
manier om een node bij te werken.

## Beheerde bestanden

Deze bestanden worden overschreven door het script - handmatige
wijzigingen daar gaan bij de volgende run verloren:

```
/etc/chrony.conf
/etc/profile.d/flow-render-node.sh
/etc/flow/render-node.env
/etc/flow/smb-credentials                     (mode 600)
/etc/sssd/conf.d/10-flow-render.conf          (mode 600)
/etc/security/limits.d/90-flow-render.conf
/etc/sysctl.d/90-flow-render.conf
/etc/systemd/system.conf.d/10-flow-limits.conf
/etc/systemd/journald.conf.d/10-flow.conf
/etc/systemd/system/deadline10launcher.service.d/10-flow-env.conf
/etc/fstab                                    (alleen toevoegen, nooit herschrijven)
```

## Openstaande punten

Dit zijn bewuste gaten, geen vergeten werk:

- **SELinux staat standaard op `permissive`.** Dat is de gangbare
  farm-keuze omdat NFS, Deadline en Foundry-installers met `enforcing`
  regelmatig AVC denials geven. Het is een afweging, geen aanbeveling. Zet
  `SELINUX_MODE="enforcing"` als jullie het wel dicht willen hebben; reken
  dan op uitzoekwerk met `ausearch`.
- **`shotgun_api3` staat uitgecommentarieerd** in `requirements.txt`.
  Autodesk distribueert die via GitHub, niet betrouwbaar via PyPI. Zet hem
  aan zodra de versie vaststaat en duidelijk is of de nodes bij github.com
  mogen.
- **Meerdere Workers per node** (`DEADLINE_WORKERS_PER_NODE > 1`) wordt
  gemeld maar niet automatisch ingericht.
- **`.env` versus het Rez-based pipeline-env-systeem** is nog niet
  uitgezocht. Dit script zet env vars via `/etc/profile.d` en
  `/etc/flow/render-node.env`; hoe dat zich verhoudt tot Rez-packages is een
  open vraag uit de Flow guidelines en hier niet ingevuld.
- **Logging/error-handling-conventie voor farm-code** is nooit vastgelegd.
  Deze scripts loggen naar `/var/log/flow-render-node/<fase>.log`; dat is een
  keuze van dit script, geen huisstandaard.
- **Niet getest op echte hardware.** De scripts zijn syntactisch
  gecontroleerd en de dry-run-paden zijn doorlopen, maar er is geen Rocky 9
  node geweest om dit tegenaan te houden. De eerste echte run hoort een
  dry-run plus een enkele node te zijn, niet de hele farm.
