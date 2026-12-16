# BARVEA — Proxmox guest defs (barvea-host, zrzut `pct/qm config` 2026-07-13)

⚠️ KEEP-IN-SYNC. Żywe pliki: `/etc/pve/lxc/<id>.conf`, `/etc/pve/qemu-server/<id>.conf`.
ZFS/datasety/sanoid: `zfs-layout.md`. Sieć/firewall: `../network/README.md`.

Host: Hetzner SX65 — AMD Ryzen 7 3700X 8C/16T, **64 GB RAM** (2×32 GB DDR4 ECC, 2 gniazda wolne, max 128 GB; odczyt `free`/`dmidecode` 2026-12-02 — wcześniejsze „12C/24T+128G” było BŁĘDNE), ARC ZFS c_max 31.4 GiB (domyślne 50%); 2×NVMe system + 4×HDD 22T RAIDZ2 `hddpool`.
⚠️ 2026-12-02: przydziały gości 90 GB na 64 GB fizycznych (z VM 999 12 GB), wolne ~2 GB → VM 999 ZATRZYMANA (+5 GB), sufit ARC `zfs_arc_max=10 GiB` (/etc/modprobe.d/zfs.conf, obok zfs_bclone_enabled=1); rozbudowa 64→128 GB ≈ 36–43 €/mies. (dodatek Hetznera, przestój) — decyzja Miko.
Host (stary opis):
Debian + Proxmox, mostki: `vmbr0` (publiczny), `vmbr1` (LAN 10.10.0.0/24, gw .1).

## Kolejność startu (startup order + ręczny krok ZFS!)
1. **RĘCZNIE po reboocie: `zfs load-key` org-datasetów** (zfs-layout.md — bez
   tego storage wstaje z pustymi share'ami!)
2. VM 100 barvea-infra (order=1) → 3. VM 101 barvea-data (2) → 4. VM 102
   barvea-app (3); LXC 200/201 `onboot=1` (bez ordera).

## LXC 200 — vault (10.10.0.50)
```
arch: amd64 / ostype: debian / unprivileged: 1 / features: nesting=1 / onboot: 1
cores: 2 / memory: 2048 / swap: 512
rootfs: hdd-pool:subvol-200-disk-0,size=8G
net0: name=eth0,bridge=vmbr1,gw=10.10.0.1,ip=10.10.0.50/24
```

## LXC 201 — barvea-storage (10.10.0.40, Samba+datad)
```
arch: amd64 / ostype: debian / unprivileged: 1 / features: nesting=1 / onboot: 1
cores: 4 / memory: 8192 / swap: 512
rootfs: hdd-pool:subvol-201-disk-0,size=16G
net0: name=eth0,bridge=vmbr1,gw=10.10.0.1,ip=10.10.0.40/24
mp2: /hddpool/orgs/cmoqugczl004fml07iemp8srs,mp=/srv/orgs/cmoqugczl004fml07iemp8srs
mp3: /hddpool/orgs/cmoiknvvz0001o507gke6cq6z,mp=/srv/orgs/cmoiknvvz0001o507gke6cq6z
mp4: /hddpool/orgs/cmpk152ja03z8l90706aew825,mp=/srv/orgs/cmpk152ja03z8l90706aew825   # org JJ, slug „jj” — WYJĄTEK <3 znaki (2026-12-11); zmiana sluga tylko z DRIVE-DNS-VETO §3 (udział Samby + ORG_SLUGS)
```
- 2026-11-20: orgi `test-drive` (cmr26ssq20000pf06fre1vy0m, mp1) i `test-org-001` (mp0, faza 0, testuser) usunięte w całości — procedura w DRIVE-DNS-VETO-2026-11.md §4. Numeracja mp ma luki (mp0, mp1), to normalne; zostały mp2–mp4 = 3 realne orgi.
- ⚠️ **KAŻDY nowy org = nowy `mpN`** (`pct set 201 -mp<N> …` + restart LXC)
  — część ręcznego org-provision (docelowo org-provision daemon).
- unprivileged → uid-shift +100000 na hoście (smb-userzy uid 5100+ w LXC =
  105100+ na hoście); ACL działają wewnątrz LXC normalnie.

## LXC 202 — barvea-rtc (10.10.0.60, LiveKit — komunikator A/V, 2026-12-16)
```
debian-13-standard / unprivileged: 1 / features: nesting=1 / onboot: 1
cores: 2 / memory: 2048 / swap: 512 / rootfs: hdd-pool:8
net0: name=eth0,bridge=vmbr1,ip=10.10.0.60/24,gw=10.10.0.1
```
- livekit-server (systemd, /etc/livekit, klucze tylko tu) + Caddy wyłącznie do certu turn.barvea.com. Publicznie przez MEDIA_IP 178.63.205.245 (usługa `barvea-media-ip` na hoście, nft DNAT 80/443/7881 tcp + 3478/7882 udp). Plan i stan: `../KOMUNIKATOR-AV-LIVEKIT-2026-12.md`. Skrypty: `../rtc/`.

## VM 100 — barvea-infra (10.10.0.10; WG hub + wg-provisiond (smb-provisiond jest na LXC 201))
```
q35 / cpu: host / cores: 2 / sockets: 1 / memory: 4096 / agent: 1 / onboot: 1
scsi0: hdd-pool:vm-100-disk-0,cache=writeback,discard=on,iothread=1,size=50G
scsihw: virtio-scsi-single / net0: virtio,bridge=vmbr1 / startup: order=1
```

## VM 101 — barvea-data (10.10.0.20; Postgres 18)
```
q35 / cpu: host / cores: 4 / memory: 24576 balloon=8192 / agent: 1 / onboot: 1
scsi0: …,size=200G   scsi1: …,size=10T   (oba writeback+discard+iothread)
scsihw: virtio-scsi-single / net0: virtio,bridge=vmbr1 / startup: order=2
```

## VM 102 — barvea-app (10.10.0.30; Caddy+Next+konwertery dwg/office/point-cloud)
```
q35 / cpu: host / cores: 8 / memory: 32768 balloon=20480 / agent: 1 / onboot: 1
   (2026-12-02: balloon 32768 → 20480 na żywo — appka realnie ~2 GB, reszta to cache gościa;
    host odzyskuje nadmiar przy >80% zajętości; 20 GB min = zapas na build Nexta przy deployu)
   (2026-11-19 noc: 24G → 32G — sidecary ifc-clash 12g + ifc-extractor 4g (kolizje/zestawienia IFC);
    suma sufitów 35g; host 64G (NIE 128G — korekta 2026-12-02), goście razem ~78G bez VM 999 + ARC → overcommit)
   (2026-11-19: 16G → 24G — suma mem_limit sidecarów 19G + appka; restart z kernelem 6.12.117)
   (2026-09-07: 4c/8G → 8c/16G — VM liczy PDAL-em chmury, konwertuje
    LibreOffice/DWG i buduje Nexta, czasem naraz; [korekta 2026-12-02: host 8C/16T + 64G, zapasu brak])
    Wcześniej 2026-09-05 balloon 4096→8192: host zabierał połowę RAM,
    build Nexta padał na OOM/heap limit. Balloon trzymać = memory.)
scsi0: hdd-pool:vm-102-disk-0,…,size=80G        (system + docker)
scsi1: hdd-pool:vm-102-disk-1,…,size=1000G      (śluza uploadu, volblocksize=64k)
scsihw: virtio-scsi-single / net0: virtio,bridge=vmbr1 / startup: order=3
```
`scsi1` → w gościu `/dev/sdb`, ext4 (`-m 0 -T largefile4`, `LABEL=upload-tmp`),
montowany na `/srv/upload-tmp` i bind-mountowany do kontenera app jako
`/upload-tmp`. **Właściciel `1001:1001`** — bez tego uploady padają na EACCES.
Podkatalog `pcp-scratch/` = TMPDIR sidecara point-cloud-preview (streamuje
źródło do 20 GB przed decymacją PDAL) — właściciel wg uid MAMBA_USER obrazu.
Dodany 2026-08-31: wcześniej śluza siedziała na named volume na dysku root
i biła się o miejsce z build cachem dockera (rośnie ~37 GB na deploy).
Szczegóły i trasa pliku: README repo, sekcja „Śluza uploadu".

## Noty
- **NVMe leży odłogiem (stan 2026-09-01):** 2× Samsung MZVLB1T0HALR 954 GB w `md2`
  na `/` hosta — zajęte 5.7 G z 929 G. WSZYSTKIE dyski VM/LXC siedzą na `hddpool`
  (4× HDD raidz2): Postgres, docker+build cache, śluza uploadu. To domyślna
  instalacja Hetznera, nigdy nie zrewidowana — nie decyzja. Docelowo (premiera /
  serwer zapasowy od zera): VM systemowe, Postgres i śluza na NVMe, HDD = dane
  orgów; opcjonalnie `special vdev` (mirror NVMe) na metadane puli — UWAGA: jego
  utrata = utrata puli. Te NVMe to OEM bez ochrony przed zanikiem zasilania —
  pod bazę produkcyjną dokupić z kondensatorami. Decyzja w pamięci sesji
  (profil dysków dla proda i dedyka — jedna decyzja, nie dwie).
- **volblocksize nowych zvoli:** pula to `raidz2` na 4 dyskach. Domyślne 8k ze
  storage daje efektywność ~33% (blok 8 KiB zajmuje 24 KiB — stąd `vm-102-disk-0`
  o rozmiarze 80 G zajmujący w puli 331 G). Nowe dyski twórz ręcznie:
  `zfs create -V <size> -b 64k hddpool/vm-<id>-disk-<n>` i dopiero podepnij
  przez `qm set`, bo `qm set` z samym rozmiarem bierze 8k ze storage.
- Wszystkie VM mają wciąż podpięte ISO `debian-13.4.0-netinst` (ide2) —
  nieszkodliwe; kandydat do `qm set <id> -ide2 none` przy porządkach.
- IP VM-ek konfigurowane W GOŚCIU (statyczne, /etc/network/interfaces), nie
  w defach Proxmoxa (poza LXC, gdzie ip= w net0).
- Odtworzenie gościa: `pct create`/`qm create` wg powyższych parametrów →
  restore usług per README danego komponentu (storage/, vault/, wg-control/).
