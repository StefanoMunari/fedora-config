#!/usr/bin/env bash
#
# Fedora safe sequential upgrade
#
# Usage:
#   ./fedora-upgrade.sh <current_version> <release_skip>
#
# Examples:
#   ./fedora-upgrade.sh 42 1    # Fedora 42 -> 43
#   ./fedora-upgrade.sh 42 2    # Fedora 42 -> 44
#
# Maximum supported release skip: 2
set -Eeuo pipefail

MAX_SKIP=2

die() {
    echo
    echo "ERROR: $*" >&2
    echo
    exit 1
}

info() {
    echo
    echo "============================================================"
    echo "$*"
    echo "============================================================"
    echo
}

pause() {
    read -rp "Premi INVIO per continuare, oppure CTRL-C per fermarti..."
}

confirm() {
    local answer
    read -rp "$1 [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]]
}

# ----------------------------------------------------------------------
# Argomenti
# ----------------------------------------------------------------------

[[ "$#" -eq 2 ]] || die \
    "Uso: $0 <versione_attuale> <numero_skip>"

CURRENT_ARG="$1"
SKIP="$2"

[[ "$CURRENT_ARG" =~ ^[0-9]+$ ]] ||
    die "La versione attuale deve essere un numero: $CURRENT_ARG"

[[ "$SKIP" =~ ^[0-9]+$ ]] ||
    die "Il numero di skip deve essere un numero: $SKIP"

(( SKIP >= 1 )) ||
    die "Il numero di skip deve essere almeno 1."

(( SKIP <= MAX_SKIP )) ||
    die "Non è consentito saltare più di $MAX_SKIP release."

CURRENT="$(rpm -E %fedora)"
NEXT=$((CURRENT_ARG + SKIP))

# ----------------------------------------------------------------------
# Privilegi
# ----------------------------------------------------------------------

[[ "$EUID" -ne 0 ]] ||
    die "Non eseguire questo script come root."

# ----------------------------------------------------------------------
# Controllo Fedora
# ----------------------------------------------------------------------

[[ -f /etc/fedora-release ]] ||
    die "Questo non sembra Fedora."

# ----------------------------------------------------------------------
# Verifica versione corrente
# ----------------------------------------------------------------------

if [[ "$CURRENT" != "$CURRENT_ARG" ]]; then
    die "La versione specificata ($CURRENT_ARG) non corrisponde alla" \
        "versione Fedora installata ($CURRENT)."
fi

echo
echo "Fedora attuale : $CURRENT"
echo "Kernel attuale : $(uname -r)"
echo "Release skip   : $SKIP"
echo "Fedora target  : $NEXT"
echo

echo "Upgrade previsto:"
echo
echo "    Fedora $CURRENT -> Fedora $NEXT"
echo

# ----------------------------------------------------------------------
# Verifica che il sistema sia realmente aggiornato
# ----------------------------------------------------------------------

info "Controllo stato DNF"

sudo dnf check

info "Controllo aggiornamenti disponibili"

# dnf5 exits 1 with --assumeno when a transaction is pending.
sudo dnf upgrade --refresh --assumeno || true

info "Controllo disponibilita' Fedora $NEXT"

# Repos for rawhide/branched also resolve, so ask Bodhi: only
# "current" means a released stable version.
STATE="$(curl -fsS --max-time 20 \
    "https://bodhi.fedoraproject.org/releases/F$NEXT" |
    python3 -c 'import sys, json; print(json.load(sys.stdin)["state"])')" ||
    die "Impossibile interrogare Bodhi per Fedora $NEXT."

[[ "$STATE" == "current" ]] ||
    die "Fedora $NEXT non e' una release stabile (stato Bodhi: $STATE)."

echo "Fedora $NEXT: $STATE"

# ----------------------------------------------------------------------
# Repository
# ----------------------------------------------------------------------

info "Repository abilitati"

sudo dnf repolist --enabled

echo
echo "ATTENZIONE:"
echo "Lo script NON disabilita o rimuove repository automaticamente."
echo "I repository di terze parti possono richiedere attenzione durante"
echo "l'upgrade della release."
echo

# ----------------------------------------------------------------------
# Pacchetti extras
#
# Informativo soltanto.
# NON rimuoviamo nulla.
# ----------------------------------------------------------------------

info "Pacchetti extras"

echo "Gli extras NON vengono rimossi automaticamente."
echo

dnf repoquery --extras || true

# ----------------------------------------------------------------------
# Pacchetti duplicati
# ----------------------------------------------------------------------

info "Controllo pacchetti duplicati"

DUPLICATES="$(dnf repoquery --duplicates || true)"

if [[ -n "$DUPLICATES" ]]; then
    echo "$DUPLICATES"
    echo
    die "Trovati pacchetti duplicati. Risolvi prima di continuare."
fi

echo "Nessun pacchetto duplicato."

# ----------------------------------------------------------------------
# Kernel
# ----------------------------------------------------------------------

info "Kernel"

echo "Kernel attivo:"
uname -r

echo
echo "Kernel installati:"
rpm -qa | grep '^kernel' | sort || true

echo

# ----------------------------------------------------------------------
# Kernel custom (make install, non gestiti da RPM)
#
# dnf non li tocca (installonly_limit conta solo pacchetti RPM), ma:
#   - l'upgrade offline deve girare su un kernel Fedora;
#   - /boot deve avere spazio per i nuovi kernel Fedora;
#   - si salva una copia completa per poterli ripristinare.
# ----------------------------------------------------------------------

info "Kernel custom"

rpm_kernel() {
    rpm -qf "/usr/lib/modules/$1/vmlinuz" &>/dev/null
}

CUSTOM_KERNELS=()
for f in /boot/vmlinuz-*; do
    v="${f#/boot/vmlinuz-}"
    [[ "$v" == 0-rescue-* ]] && continue
    rpm_kernel "$v" || CUSTOM_KERNELS+=("$v")
done

if (( ${#CUSTOM_KERNELS[@]} )); then
    printf '  %s\n' "${CUSTOM_KERNELS[@]}"
else
    echo "Nessun kernel custom."
fi

rpm_kernel "$(uname -r)" ||
    die "Kernel attivo $(uname -r) non Fedora. Riavvia su un kernel" \
        "Fedora prima dell'upgrade."

DEFAULT_KERNEL="$(sudo grubby --default-kernel)"
DEFAULT_VER="${DEFAULT_KERNEL#/boot/vmlinuz-}"
echo "Kernel di default GRUB: $DEFAULT_VER"

rpm_kernel "$DEFAULT_VER" ||
    die "Il default GRUB e' un kernel custom: l'upgrade offline partirebbe" \
        "su quello. Esegui: sudo grubby --set-default" \
        "/boot/vmlinuz-$(uname -r)"

# Space in /boot. New Fedora kernels: one for F$NEXT, plus one if the
# pre-upgrade update brings a newer F$CURRENT kernel. Once
# installonly_limit is reached the oldest kernel is erased before the
# new initramfs is generated, so only kernels filling free slots need
# room. Keep at least one slot as safety margin.
KSIZE="$(du -cb "/boot/vmlinuz-$(uname -r)" \
    "/boot/initramfs-$(uname -r).img" | tail -1 | cut -f1)"
LIMIT="$(dnf --dump-main-config 2>/dev/null |
    awk -F' = ' '$1 == "installonly_limit" { print $2 }')"
LIMIT="${LIMIT:-3}"
INSTALLED="$(rpm -q kernel-core | wc -l)"

rc=0
sudo dnf -q check-upgrade kernel-core &>/dev/null || rc=$?
NEW=1
(( rc == 100 )) && NEW=2

SLOTS=$(( LIMIT - INSTALLED ))
(( SLOTS > NEW )) && SLOTS=$NEW
(( SLOTS < 1 )) && SLOTS=1

echo "Kernel Fedora: installati $INSTALLED, limite $LIMIT, nuovi $NEW"
NEED=$(( KSIZE * SLOTS + 50 * 1024 * 1024 ))
FREE="$(df -B1 --output=avail /boot | tail -1 | tr -d ' ')"

echo "Spazio /boot: libero $((FREE >> 20)) MiB, richiesto $((NEED >> 20)) MiB"

(( FREE >= NEED )) ||
    die "Spazio insufficiente in /boot. Opzioni: installonly_limit=2 in" \
        "/etc/dnf/dnf.conf, oppure rimuovere l'immagine rescue."

# ----------------------------------------------------------------------
# Spazio disco
# ----------------------------------------------------------------------

info "Spazio disco"

df -h /
echo
df -h "$HOME"

# ----------------------------------------------------------------------
# Backup
#
# SOLO configurazione e inventari.
# NON viene fatto backup della HOME.
# ----------------------------------------------------------------------

BACKUP_DIR="$HOME/fedora-upgrade-backup-${CURRENT}-to-${NEXT}-$(date +%Y%m%d-%H%M%S)"

info "Backup configurazione"

mkdir -p -m 700 "$BACKUP_DIR"

echo "Backup:"
echo "  $BACKUP_DIR"
echo

cat /etc/fedora-release \
    > "$BACKUP_DIR/fedora-release.txt"

uname -a \
    > "$BACKUP_DIR/uname.txt"

rpm -E %fedora \
    > "$BACKUP_DIR/fedora-version.txt"

rpm -qa | sort \
    > "$BACKUP_DIR/packages.txt"

dnf repoquery --userinstalled 2>/dev/null |
    sort \
    > "$BACKUP_DIR/user-installed-packages.txt" || true

dnf repolist --all \
    > "$BACKUP_DIR/repositories.txt"

# Copia repository
sudo cp -a \
    /etc/yum.repos.d \
    "$BACKUP_DIR/yum.repos.d"

# Copia configurazione DNF
sudo cp -a \
    /etc/dnf \
    "$BACKUP_DIR/dnf"

# Copia configurazione RPM
sudo cp -a \
    /etc/rpm \
    "$BACKUP_DIR/rpm"

# ----------------------------------------------------------------------
# Backup /etc
# ----------------------------------------------------------------------

info "Backup /etc"

# The archive contains secrets (/etc/shadow, ssh host keys): keep it
# root-owned and mode 600. tar exit 1 = "file changed while reading".
sudo tar --warning=no-file-changed -czf \
    "$BACKUP_DIR/etc.tar.gz" \
    /etc || (( $? == 1 )) || die "Backup /etc fallito."

sudo chmod 600 \
    "$BACKUP_DIR/etc.tar.gz"

ls -lh "$BACKUP_DIR/etc.tar.gz"

# ----------------------------------------------------------------------
# Backup kernel custom
# ----------------------------------------------------------------------

for v in "${CUSTOM_KERNELS[@]}"; do
    info "Backup kernel custom $v"

    paths=()
    for p in "/boot/vmlinuz-$v" "/boot/initramfs-$v.img" \
             "/boot/System.map-$v" "/boot/config-$v" \
             "/usr/lib/modules/$v"; do
        sudo test -e "$p" && paths+=("$p")
    done
    while IFS= read -r p; do
        paths+=("$p")
    done < <(sudo find /boot/loader/entries -name "*-$v.conf")

    sudo tar -czf "$BACKUP_DIR/kernel-$v.tar.gz" "${paths[@]}"
    sudo chmod 600 "$BACKUP_DIR/kernel-$v.tar.gz"
    ls -lh "$BACKUP_DIR/kernel-$v.tar.gz"
done

# ----------------------------------------------------------------------
# Repository Git
#
# Solo inventario, nessuna modifica.
# ----------------------------------------------------------------------

info "Repository Git nella HOME"

# -xdev: do not descend into FUSE/network mounts (e.g. rclone).
find "$HOME" \
    -xdev \
    -type d \
    -name .git \
    -prune \
    -print \
    2>/dev/null \
    > "$BACKUP_DIR/git-repositories.txt" || true

cat "$BACKUP_DIR/git-repositories.txt" || true

# ----------------------------------------------------------------------
# Pacchetti manuali
# ----------------------------------------------------------------------

info "Pacchetti installati manualmente"

dnf repoquery --userinstalled 2>/dev/null |
    sort || true

# ----------------------------------------------------------------------
# Conferma prima di aggiornare
# ----------------------------------------------------------------------

info "Pronto per Fedora $CURRENT -> Fedora $NEXT"

echo "NON verranno:"
echo
echo "  - rimossi pacchetti"
echo "  - modificati file nella HOME"
echo "  - usati --allowerasing"
echo "  - effettuati reboot automatici"
echo
echo "Verrà invece:"
echo
echo "  1. aggiornata Fedora $CURRENT"
echo "  2. scaricato l'upgrade verso Fedora $NEXT"
echo "  3. lasciato a te il reboot"
echo

pause

# ----------------------------------------------------------------------
# Aggiornamento completo release corrente
# ----------------------------------------------------------------------

info "Aggiornamento Fedora $CURRENT"

sudo dnf upgrade --refresh

# ----------------------------------------------------------------------
# Verifica dopo aggiornamento
# ----------------------------------------------------------------------

info "Verifica post-update"

sudo dnf check

# ----------------------------------------------------------------------
# Download upgrade
# ----------------------------------------------------------------------

info "Download Fedora $CURRENT -> Fedora $NEXT"

echo "Download dell'upgrade."
echo
echo "NON verrà usato --allowerasing."
echo

sudo dnf system-upgrade download \
    --releasever="$NEXT" \
    --refresh

# ----------------------------------------------------------------------
# Fine download
# ----------------------------------------------------------------------

info "DOWNLOAD COMPLETATO"

echo "Fedora $CURRENT -> Fedora $NEXT è pronta."

echo
echo "Backup:"
echo "  $BACKUP_DIR"
echo

echo "Adesso NON riavvio automaticamente."

echo
echo "Quando hai verificato che non ci siano errori sopra:"
echo
echo "    sudo dnf system-upgrade reboot"
echo

echo "Durante il reboot Fedora eseguirà l'upgrade offline."
echo

echo "Dopo il reboot aspetta che KDE sia completamente avviato,"
echo "poi esegui:"
echo
echo "    cat /etc/fedora-release"
echo "    uname -r"
echo "    sudo dnf check"
echo "    sudo dnf upgrade --refresh"
echo "    sudo dnf system-upgrade clean"
echo "    sudo dnf install -y rpmconf remove-retired-packages"
echo "    sudo rpmconf -a"
echo "    remove-retired-packages $CURRENT"
echo

for v in "${CUSTOM_KERNELS[@]}"; do
    echo "Kernel custom $v (initramfs ricostruito con dracut F$NEXT):"
    echo
    echo "    sudo dracut --force --kver '$v'"
    echo "    sudo grubby --info '/boot/vmlinuz-$v'"
    echo "    # ripristino: sudo tar -xzf" \
        "'$BACKUP_DIR/kernel-$v.tar.gz' -C /"
    echo
done

echo "Se tutto è OK, per il prossimo upgrade:"
echo
echo "    $0 $NEXT 1"
echo
echo "oppure, se vuoi saltare due release:"
echo
echo "    $0 $NEXT 2"

info "Fine Fedora $CURRENT -> Fedora $NEXT"

