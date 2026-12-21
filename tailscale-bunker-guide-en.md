# Complete Guide: Isolated Network Bunker via Tailscale Exit Node (Raspberry Pi 5)

This guide covers setting up an isolated Linux `network namespace` on your Ubuntu workstation that routes all bunker traffic through a **Raspberry Pi 5** acting as a **Tailscale Exit Node**, with full profile and credential isolation inside **`~/.bunker-profiles`** and local Docker port bridging (`5433`, `6380`, `1026`, `1081`).

---

## 1. Recommended Hardware Configuration

* **Board:** **Raspberry Pi 5 (2 GB RAM)** — optimal balance of cost and throughput (hardware crypto acceleration yields ~700–900+ Mbps over WireGuard/Tailscale, while the headless OS uses under 200 MB RAM).
* **Power Supply:** Official **Raspberry Pi 27W USB-C Power Supply (5.1V / 5A)** — prevents voltage drops under sustained network load.
* **Storage:** Reliable **16–32 GB microSD card (Application Class A1/A2)** or **High Endurance** series (e.g., SanDisk Extreme, Samsung EVO Plus).
* **Cooling:** Official **Raspberry Pi 5 Active Cooler** or a passive aluminum heatsink case.
* **Network:** Wired Ethernet (`eth0`) connected directly to your home router.

---

## 2. Preparing a Brand-New Raspberry Pi 5 from Scratch (Before First SSH)

1. Install **Raspberry Pi Imager** on your computer (`sudo apt install rpi-imager` or download from the official site).
2. Insert the microSD card and open **Raspberry Pi Imager**:
   * **Choose Device:** `Raspberry Pi 5`
   * **Choose OS:** `Raspberry Pi OS (other)` → **`Raspberry Pi OS Lite (64-bit)`** (headless image without desktop).
   * **Choose Storage:** select your microSD card.
3. Click **Next** → **Edit Settings** before flashing:
   * **General:** set hostname (e.g., `rpi-bunker`), username (`pi`), a strong password, and your time zone.
   * **Services:** check **Enable SSH** → select **Use password authentication** (or paste your public SSH key).
4. Flash the card, insert it into the Raspberry Pi 5, connect Ethernet, and plug in the power supply.
5. After 1–2 minutes, connect via SSH from your workstation:
   ```bash
   ssh pi@rpi-bunker.local
   ```
   *(If `.local` does not resolve, check your router's DHCP client list for the Pi's LAN IP address.)*

---

## 3. Base OS Setup & Optimization on Raspberry Pi 5

Run these steps on the Raspberry Pi 5 after your first SSH login:

### 3.1. System Update & SD Card Protection (Logs in RAM)
```bash
sudo apt-get update && sudo apt-get full-upgrade -y
sudo apt-get install -y ethtool ufw

# Mount /var/log in RAM (tmpfs) to extend microSD lifespan
echo "tmpfs /var/log tmpfs defaults,noatime,nosuid,mode=0755,size=100m 0 0" | sudo tee -a /etc/fstab
```

### 3.2. Disable Unused Wi-Fi and Bluetooth (Lower Heat & Power)
```bash
sudo tee -a /boot/firmware/config.txt >/dev/null <<'EOF'
dtoverlay=disable-wifi
dtoverlay=disable-bt
EOF
```

### 3.3. Network Tuning (TCP BBR + Hardware UDP GRO on RP1)
```bash
# Enable TCP BBR congestion control and larger socket buffers
sudo tee /etc/sysctl.d/99-tailscale-opt.conf >/dev/null <<'EOF'
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 26214400
net.core.wmem_max = 26214400
EOF
sudo sysctl --system

# Persist UDP GRO forwarding on the RP1 network interface across reboots
sudo tee /etc/systemd/system/tailscale-udp-opt.service >/dev/null <<'EOF'
[Unit]
Description=Tailscale UDP GRO optimization
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'NETDEV=$(ip -o route get 8.8.8.8 | cut -f 5 -d " "); ethtool -K "$NETDEV" rx-udp-gro-forwarding on rx-gro-list off || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now tailscale-udp-opt.service
```

Reboot the Raspberry Pi 5 (`sudo reboot`) to apply kernel and `config.txt` changes.

---

## 4. Configuring Tailscale Exit Node & Firewall on Raspberry Pi 5

1. Install Tailscale and advertise the node as an Exit Node:
   ```bash
   curl -fsSL https://tailscale.com/install.sh | sh
   sudo tailscale up --advertise-exit-node
   ```
2. Open the authentication URL printed in the terminal, sign in to your Tailscale account, and in the Tailscale Admin Console (**Machines → `...` next to `rpi-bunker` → Edit route settings**), enable **Use as exit node**.
3. Retrieve the Pi's Tailscale IPv4 address (`100.x.y.z`):
   ```bash
   tailscale ip -4
   ```
4. Configure UFW and forward UDP port **`41641`** on your home router to the Raspberry Pi 5's LAN IP so connections establish direct peer-to-peer tunnels without DERP relays:
   ```bash
   sudo ufw allow in on tailscale0
   sudo ufw allow 41641/udp
   sudo ufw allow ssh
   sudo ufw enable
   ```

---

## 5. Deploying the Isolated Bunker on Your Workstation

1. Run the installer **`install-bunker-tailscale-v4.sh`** on your Ubuntu workstation:
   ```bash
   sudo bash install-bunker-tailscale-v4.sh
   ```
   When prompted, enter the Tailscale IP (`100.x.y.z`) of your Raspberry Pi 5.
2. On first run, open the Tailscale login link printed for the isolated bunker node (`tailscale-bunker`) in your browser.

### What the Installer Configures Automatically:
* **Network Kill Switch (`bunker`):** all outbound traffic inside the bunker routes strictly through `tailscale-bunker` to your Exit Node; IPv6 is disabled, and DNS is pinned to `1.1.1.1` and `8.8.8.8` in `/etc/netns/bunker/resolv.conf`.
* **Full Folder Isolation for Profiles & Credentials (`~/.bunker-profiles`):**
  * **VS Code (Bunker)** settings and sessions are stored inside **`~/.bunker-profiles/vscode`** (`--user-data-dir=~/.bunker-profiles/vscode --password-store="basic"`).
  * **Chrome (Bunker)** profile, cookies, and passwords are stored inside **`~/.bunker-profiles/chrome`** (`--user-data-dir=~/.bunker-profiles/chrome --password-store="basic"`).
  * Inside `in-bunker`, **`XDG_DATA_HOME`** (`~/.bunker-profiles/secrets/data`) and **`XDG_CONFIG_HOME`** (`~/.bunker-profiles/secrets/config`) are redirected to dedicated folders while `GNOME_KEYRING_CONTROL`, `SSH_AUTH_SOCK`, and `DBUS_SESSION_BUS_ADDRESS` are cleared — preventing bunker apps from reading or writing to the host Ubuntu keyring.
* **Local Docker Bridges (`10.200.1.1`):** PostgreSQL (`5433`), Redis (`6380`), and Mailcatcher (`1026`, `1081`) are bridged via the virtual gateway `10.200.1.1`, avoiding `127.0.0.1` port conflicts when running `bin/dev-infra up -d`.

---

## 6. Verification & Daily Usage

* **Verify bunker status:**
  ```bash
  check-bunker
  ```
* **Launch GUI apps:** use the **VS Code (Bunker)** and **Chrome (Bunker)** desktop shortcuts.
* **Run any CLI command inside the bunker:**
  ```bash
  in-bunker curl -4 -s https://api.ipify.org
  ```
