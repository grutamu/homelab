# 🎮 `games.calzone.zone` — Friend's Guide

Welcome to the game server! Everything runs behind **Tailscale** (a tiny app that gives our group a private tunnel to the server), so nobody random on the internet can mess with our worlds.

---

## ⚡ Quick Cheat Sheet (Bookmark This!)

| What you need | Where to go |
|---|---|
| **Minecraft Server Address** | `games.calzone.zone` |
| **Admin Panel (Web Browser)** | `https://games.calzone.zone` |
| **VPN App (Must be ON to play!)** | **Tailscale** |

> **The #1 Rule:** If nothing is loading or Minecraft can't connect, check that **Tailscale is turned ON** first. 99% of the time, it's just turned off.

---

## Step 1: Set Up Tailscale (One-Time Setup)

You only have to do this once per computer. It takes about 3 minutes and it's free.

### 1. Create a Tailscale account
1. Go to **[tailscale.com](https://tailscale.com)** and click **Get Started** (or **Sign Up**).
2. Sign in with **Google, Apple, Microsoft, or GitHub** — whatever is easiest for you.
   - If it asks what you're using Tailscale for, just pick **Personal**.

### 2. Install the Tailscale app
1. Download and install Tailscale for your computer (Windows or Mac): **[tailscale.com/download](https://tailscale.com/download)**
2. Open the Tailscale app and click **Log in**.
3. Sign in with the **same account** you just created in step 1.
4. Once it's signed in, you'll see the Tailscale icon (a little grid of dots) in your **menu bar** (Mac, top-right) or **system tray** (Windows, bottom-right). Make sure it says **Connected**.

### 3. Accept the invite for `games`
1. Ask me for the **Tailscale share link** (or check your email for a Tailscale invite).
2. Click the invite link in your browser.
3. Make sure you're logged into your Tailscale account, then click **Accept Invite**.
4. Click the Tailscale icon in your taskbar/menu bar — you should now see **`games`** listed under your devices (it may show up under **Shared** or **Network Devices**).

> **Tip:** If the invite link gives an error, make sure your browser is logged into the same account you signed up with, or try opening the link in an Incognito/Private window and signing in there.

---

## Step 2: Join the Minecraft Server

1. Make sure **Tailscale is ON and Connected**.
2. Open **Minecraft: Java Edition** using the same Minecraft version the server is running.
3. Click **Multiplayer** → **Add Server**.
4. Fill in:
   - **Server Name:** `Calzone Zone` *(or whatever you want)*
   - **Server Address:** `games.calzone.zone`
5. Click **Done**, then double-click the server to hop in!

*(No port number needed — just `games.calzone.zone`.)*

---

## Step 3: Open the Admin Panel

The admin panel lets you start/restart the server, run commands, take backups, and install plugins — right from your web browser.

1. Make sure **Tailscale is ON and Connected**.
2. Open **[https://games.calzone.zone](https://games.calzone.zone)** in your browser.
3. Log in with the **username and password** I sent you.
4. You'll see a list of game server **Instances** (like **Minecraft01**).
5. Click **Manage** on the Minecraft server card to open its controls.

*(If you ever get lost in the menus, click **Instances** at the top-left to get back to the main screen.)*

---

## Step 4: Basic Server Management

Once you've clicked **Manage** on the Minecraft instance, here are the only tabs in the left sidebar you really need to care about:

### 🟢 `Status` — Starting, Stopping & Checking Health
- **Start / Stop / Restart:** Use these buttons to turn the server on, off, or reboot it.
  - **Always give people a heads-up in chat before hitting Stop or Restart!**
  - **Avoid clicking "Kill"** unless the server is completely frozen and won't stop after a minute or two. `Stop` saves the world cleanly; `Kill` yanks the power cord.
- You can also see **who's online** and how much CPU/RAM the server is using here.

### 💬 `Console` — Live Logs & Server Commands
The Console shows everything happening on the server in real time and lets you run admin commands from the box at the bottom.

> **Heads up:** Don't put a `/` before commands in the Console! (Use `/` in-game, no `/` in the Console.)

Handy commands you can type in the Console:
- `say Restarting the server in 2 minutes!` — Broadcast a message to everyone online
- `save-all` — Force-save the world right now
- `op <PlayerName>` — Give someone in-game admin powers
- `whitelist add <PlayerName>` — Let a new friend join (if whitelist is on)
- `time set day` — Make it daytime
- `weather clear` — Stop the rain
- `gamerule keepInventory true` — Stop losing your stuff when you die

### 💾 `Backups` — Your Safety Net
**Always take a backup before installing plugins, updating plugins, or changing major settings!**
1. Click **Backups** on the left sidebar.
2. Click **Take Backup** and give it a quick note (like `"before adding treechopper"`).
3. Wait for it to finish — it usually only takes a few seconds.
4. If something ever goes sideways, come back to **Backups**, find your good backup, and click **Restore**.

### ⚙️ `Configuration` — Tweaking Server Rules
Under **Configuration** → **Minecraft**, you can change everyday settings like:
- Difficulty, PvP, View Distance, Max Players, Message of the Day (MOTD), Whitelist, etc.
- **Remember:** Most setting changes only take effect after you hit **Restart** on the **Status** tab.

---

## Step 5: Installing & Updating Plugins

> **Before you touch plugins:**
> 1. Click **Backups** → **Take Backup** (takes 5 seconds, saves hours of pain).
> 2. Make sure any plugin you grab supports our **Minecraft version** and server type (e.g., Paper/Spigot).

### Method 1: The Easy Way — Built-in `Store` Tab (Recommended)
The admin panel has a built-in plugin store connected to Modrinth and Paper Hangar.

**To install a plugin:**
1. Inside the Minecraft instance, click **Store** in the left sidebar.
2. Pick a source (like **Modrinth** or **Paper Hangar**) and search for the plugin you want.
3. Click **Install** — AMP automatically grabs the right file and puts it in the `plugins` folder for you.
4. Go to **Status** and click **Restart** so the plugin loads up.

**To update a plugin:**
1. Open the **Store** tab and view your installed plugins.
2. Click **Update** next to any plugin that has a new version available.
3. Go to **Status** and click **Restart**.

### Method 2: Manual Upload — Using `File Manager`
Use this if a plugin isn't listed in the Store or you already downloaded a `.jar` file yourself (from [Modrinth](https://modrinth.com/plugins), [Hangar](https://hangar.papermc.io/), or SpigotMC).

**To install a plugin manually:**
1. Download the plugin's `.jar` file to your computer.
2. In the admin panel, click **File Manager** on the left sidebar.
3. Double-click the **`plugins`** folder to open it.
4. **Drag and drop** your `.jar` file right into the browser window to upload it.
5. Go to **Status** and click **Restart**.

**To update a plugin manually:**
1. Go to **File Manager** → **`plugins`**.
2. **Delete the old `.jar` file** for that plugin (right-click → Trash/Delete).
   - **Don't delete the plugin's folder!** The folder holds your saved settings — only replace the `.jar` file.
3. Drag and drop the **new `.jar` file** into the `plugins` folder.
4. Go to **Status** and click **Restart**.

**Editing a plugin's config (optional):**
- Go to **File Manager** → **`plugins`** → open the plugin's folder → double-click `config.yml` (or similar) to edit it, hit **Save**, and **Restart** the server.

---

## 🧯 Help! Something Isn't Working

### "I can't open `games.calzone.zone` or Minecraft says Can't Connect / Unknown Host"
- **Check Tailscale!** Click the Tailscale icon in your taskbar/menu bar and make sure it says **Connected**.
- Check that **`games`** shows up in your Tailscale device list. If not, you may still need to accept the share link (Step 1.3).
- Still stuck? Quit and reopen Tailscale — sometimes it just needs a nudge after your computer wakes from sleep.

### "Minecraft says `Outdated client` or `Outdated server`"
- Your Minecraft launcher is on a different version than the server.
- Check the version shown on the admin panel's **Status** page (or ask in the group chat), then pick that same version in your Minecraft Launcher under **Installations**.

### "I installed a plugin and now the server won't start / keeps crashing!"
Don't sweat it — super easy fix:
1. Go to **Status** and click **Stop** (if it's stuck in a restart loop).
2. Go to **File Manager** → **`plugins`**, and delete the `.jar` file you just added.
3. Go back to **Status** and click **Start**.
4. *(Or if it's still acting weird, go to **Backups** and **Restore** the backup you took right before!)*

### "The server feels laggy"
1. Check **Status** to see if CPU or RAM is maxed out.
2. Warn everyone in chat (`say Quick restart to clear lag!`) and hit **Restart**.
3. If it's still weird or the whole admin panel says offline, just text me and I'll kick the box.
