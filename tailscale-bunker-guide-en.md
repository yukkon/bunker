# Guide: Isolated Network Bunker Based on Tailscale Exit Node (Raspberry Pi 5 / VPS)

## 0. Recommended Hardware Configuration

The optimal choice for a home **Tailscale Exit Node** is the **Raspberry Pi 5 (2 GB RAM model)**:

* **Why Raspberry Pi 5:** Its CPU features hardware-accelerated cryptography, allowing WireGuard/Tailscale encrypted tunnel speeds to reach **700–900+ Mbps** without bottlenecking a gigabit home internet connection.
* **Why 2 GB RAM:** *Raspberry Pi OS Lite* (headless, without a desktop environment) and the `tailscaled` daemon consume **under 200 MB of RAM** combined, leaving more than tenfold headroom—there is no need to overpay for the 4 GB or 8 GB models.
* **Essential Accessories for Reliable 24/7 Operation:**
  1. **Official Raspberry Pi 27W USB-C Power Supply (5V / 5A)** — prevents voltage drops and network freezes.
  2. **16–32 GB Class A1/A2 or High Endurance microSD Card** (e.g., SanDisk High Endurance, SanDisk Extreme, or Samsung EVO Plus).
  3. **Cooling:** Official *Raspberry Pi Active Cooler* or a solid passive aluminum heatsink case.
  4. **Ethernet Patch Cable (Cat 5e / Cat 6)** to connect the board directly to your router via wired LAN.

---

## 1. Setting Up a Brand New Raspberry Pi 5 from Scratch (Before First SSH Connection)

If you have just unboxed your Raspberry Pi 5 and do not have a monitor and keyboard connected to it:

### Step 1. Flashing the OS onto the microSD Card
1. Insert the microSD card into your main computer's card reader.
2. Download and launch the official **Raspberry Pi Imager** utility (`sudo apt install rpi-imager` on Ubuntu/Zorin OS, or from `raspberrypi.com/software`).
3. Click **Choose Device** → select **Raspberry Pi 5**.
4. Click **Choose OS** → **Raspberry Pi OS (other)** → select **Raspberry Pi OS Lite (64-bit)** (the headless version without a desktop environment—ideal for a server, runs faster, and puts less wear on the SD card).
5. Click **Choose Storage** → select your microSD card.

### Step 2. Pre-configuring SSH and User Credentials Before Flashing
1. Click **Next** — a prompt will appear asking to apply OS Customisation settings. Click **Edit Settings**.
2. Under the **General** tab:
   * **Set hostname:** enter `rpi-bunker` (you will use this hostname to reach the board over the local network).
   * **Set username and password:** create a username (e.g., `pi`) and a strong password.
   * **Configure wireless LAN:** **leave unchecked** since the board will be connected via Ethernet cable (wired is more reliable and faster than Wi-Fi).
3. Under the **Services** tab:
   * Check **Enable SSH** and select **Use password authentication** (or paste your public SSH key).
4. Click **Save** → **Yes** → wait for the write and verification process to complete.

### Step 3. First Boot and Connecting via SSH
1. Insert the microSD card into the Raspberry Pi 5, connect the **Ethernet cable** from your router, and plug in the power supply last.
2. Wait 1–2 minutes for the system to complete initial setup and expand the filesystem.
3. Connect from your main computer via SSH:
   ```bash
   ssh pi@rpi-bunker.local
   ```
   *(If `.local` does not resolve, check the IP address assigned to the board in your router's connected devices list—for example, `192.168.1.50`—and connect directly: `ssh pi@192.168.1.50`.)*

### Step 4. System Update and Protecting the SD Card from Wear
Once logged in via SSH, update the system and move temporary logs into RAM (`tmpfs`) to extend the lifespan of your microSD card:

```bash
sudo apt-get update && sudo apt-get full-upgrade -y
echo 'tmpfs /var/log tmpfs defaults,noatime,nosuid,mode=0755,size=100m 0 0' | sudo tee -a /etc/fstab
```

---

## 2. Configuring the Raspberry Pi 5 (or VPS) as a Tailscale Exit Node

### Step 1. Enable IP Forwarding
```bash
echo 'net.ipv4.ip_forward = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
echo 'net.ipv6.conf.all.forwarding = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
sudo sysctl -p /etc/sysctl.d/99-tailscale.conf
```

### Step 2. Install Tailscale and Start as an Exit Node
```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --advertise-exit-node
sudo tailscale set --auto-update
```
1. Open the authentication link printed in the terminal in your browser.
2. In the Tailscale web admin console (**Machines**), click `...` next to your Raspberry Pi 5 → **Edit route settings...** → enable **Use as exit node** and click **Save**.
3. In the same `...` menu, select **Disable key expiry** so the node key does not expire every 180 days.

### Step 3. Configure the Firewall (UFW) on the Raspberry Pi 5
```bash
sudo apt-get install -y ufw
sudo ufw default deny incoming
sudo ufw default allow outgoing

# Allow SSH and the WireGuard port
sudo ufw allow 22/tcp
sudo ufw allow 41641/udp
sudo ufw allow in on tailscale0

# Allow forwarding traffic from the bunker out to the internet via Ethernet (eth0)
NETDEV=$(ip -o route get 8.8.8.8 | cut -f 5 -d " ")
sudo ufw route allow in on tailscale0 out on "$NETDEV"
sudo ufw route allow in on "$NETDEV" out on tailscale0

sudo ufw --force enable
```

### Step 4. Auto-Restart and Nightly Unattended Updates
```bash
# Guarantee tailscaled restarts automatically on failure
sudo mkdir -p /etc/systemd/system/tailscaled.service.d
sudo tee /etc/systemd/system/tailscaled.service.d/restart.conf >/dev/null <<'EOF'
[Service]
Restart=always
RestartSec=5s
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now tailscaled

# Automatic security updates and nightly reboot at 04:00 when required by kernel updates
sudo apt-get install -y unattended-upgrades
sudo tee /etc/apt/apt.conf.d/51auto-reboot >/dev/null <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
sudo systemctl enable --now unattended-upgrades
```

---

## 3. Port Forwarding `41641/UDP` on Your Home Router (for Direct P2P)

To ensure your bunker connects directly to the Raspberry Pi 5 over WireGuard without falling back to Tailscale relay servers (DERP):

1. Find the local IP and MAC address of the Ethernet interface on your Raspberry Pi 5:
   ```bash
   ip -br addr show eth0 && ip -br link show eth0
   ```
2. In your router's admin panel under **DHCP Reservation / Static Lease**, bind that IP (e.g., `192.168.1.50`) to your Raspberry Pi 5's MAC address.
3. Under **Port Forwarding / Virtual Servers**, create a rule:
   * **External Port:** `41641`
   * **Internal IP:** Your Raspberry Pi 5's local IP (`192.168.1.50`)
   * **Internal Port:** `41641`
   * **Protocol:** strictly **`UDP`**

---

## 4. Deploying the Bunker on Your Workstation and Diagnostics

1. Retrieve the Tailscale IP of your Raspberry Pi 5 (`100.x.x.x`):
   ```bash
   tailscale ip -4
   ```
2. On your workstation, run the installer script `install-bunker-tailscale-v2.sh` and enter this IP (`100.x.x.x`).
3. Verify direct tunnel status (`direct` instead of `relay`), external IP, and Docker port bridges at any time by running:
   ```bash
   check-bunker
   ```
