<div align="center">
  <br>
  <a href="https://discord.gg/aZ9HbYXKur"><img src="https://raw.githubusercontent.com/rooootdev/JESSI/main/gay2_electricboogaloo.png" alt="JESSI Logo" width="200"></a>
  <br>
  <h1>JESSI</h1>
</div>

<h4 align="center">Java Edition Servers Suck on iOS</h4>

<p align="center">
  <a href="https://discord.gg/aZ9HbYXKur">
    <img src="https://img.shields.io/badge/Discord-Join%20Server-7289DA.svg" alt="Discord">
  </a>
  <a href="https://github.com/baconium/JESSI/stargazers">
    <img src="https://img.shields.io/github/stars/baconium/JESSI?style=social" alt="GitHub stars">
  </a>
  <a href="https://github.com/baconium/JESSI/issues">
    <img src="https://img.shields.io/github/issues/baconium/JESSI" alt="GitHub issues">
  </a>
  <a href="https://github.com/baconium/JESSI/releases">
    <img src="https://img.shields.io/github/v/release/baconium/JESSI" alt="Release">
  </a>
  <a href="https://github.com/baconium/JESSI/releases">
    <img src="https://img.shields.io/github/downloads/baconium/JESSI/total?color=blue" alt="GitHub downloads">
  </a>
</p>

<p align="center">
  <a href="#basic-information">Basic Information</a> •
  <a href="#livecontainer">LiveContainer</a> •
  <a href="#features">Features</a> •
  <a href="#buildingmiscellaneous-extra-info">Build / Misc</a>
  <br><br>
  (you should like totally join the discord btw, its pretty tuff)
</p>

# Basic Information

JESSI is an iOS app that runs Minecraft: Java Edition servers natively on iOS, targeting iOS 14+. JESSI runs on both jailed and jailbroken iOS, only requiring JIT to do so.

JESSI is designed specifically to be as easy to use as possible, even if you have never hosted a Minecraft server before. The UI is simple to understand and use, making JESSI the best beginner friendly option to host a minecraft server.

Tutorials for installing JESSI can be found in [the wiki for this repo](https://github.com/Baconium/JESSI/wiki). More tutorials for specific features will be coming shortly, as well as video tutorials!

You can download the ipa directly here or add the altsource (nightly pulls from the super beta release):

<table>
<tr>
<td>
Stable
</td>
<td>
<a href="https://altdirect.app/?url=https://github.com/Baconium/JESSI/releases/download/source/source.json" target="_blank">
   <img src="https://altdirect.app/assets/png/AltSource_Blue.png" alt="Add AltSource" width="200"/>
</a>
</td>
<td>
<a href="https://github.com/Baconium/JESSI/releases/latest/download/JESSI.ipa" target="_blank">
   <img src="https://altdirect.app/assets/png/Download_Blue.png" alt="Download .ipa" width="200"/>
</a>
</td>
</tr>
<tr>
<td>
Nightly
</td>
<td>
<a href="https://altdirect.app/?url=https://github.com/Baconium/JESSI/releases/download/source/nightlysource.json" target="_blank">
   <img src="https://altdirect.app/assets/png/AltSource_Blue.png" alt="Add AltSource" width="200"/>
</a>
</td>
<td>
<a href="https://github.com/Baconium/JESSI/releases/download/super-beta/JESSI.ipa" target="_blank">
   <img src="https://altdirect.app/assets/png/Download_Blue.png" alt="Download .ipa" width="200"/>
</a>
</td>
</tr>
</table>

# LiveContainer

While this repo won't directly give you a guide on how to use/install LiveContainer, JESSI should work inside of LiveContainer. I strongly recommend launching JESSI *without* JIT inside of LiveContainer, then importing your pairing file into JESSI. You may have to enable the "Fix File Picker" option inside of LiveContainer to do that. You can also just put your pairing file in the root of JESSI's Documents folder in it's data container, named "pairingFile.plist". JESSI's built-in JIT enabler works inside of LiveContainer.

# Features

JESSI is still being actively developed, and plenty of more features will come. Here's a list of some of JESSI's most important features:

- Ability to run minecraft servers (duh)
- Built in JVM downloader, pick between Java 8, 17, 21, or 25 (or download all of them!)
- Automatic JIT enabler (iOS 17.4+)
- Server memory allocation slider
- Easy to use server creator, with support for several server softwares
- A file manager that allows you to easily manage several servers
- Network tunneling via JESSI Pro and playit.gg, plus UPnP support
- Integrated mod, modpack, resource pack, and datapack downloading via Modrinth and CurseForge
- Automatic resource pack merger
- Keep alive, run the server in the background even with the screen off
- Server config GUI

## Direct connections and relay fallback

Choose **Settings → Connection → JESSI Pro**. **Always use relay** starts on so your IP stays private. Turn it off to allow direct Java connections. JESSI may request a temporary TCP port on your router and publish your IP in DNS after the relay verifies it can reach your server. Cached addresses can persist after you stop. Changing modes reconnects the tunnel.

Share the one Minecraft address on the Launch screen. Java 1.3 (including the prerelease) and later can find the port using DNS. Java 1.2.x sends the hostname on join but omits it from server-list pings. For 1.2.x and earlier, copy the address with its port so both joining and server-list checks use the right server. Extra ports and Eaglercraft continue through the relay.

## Keeping JESSI Pro online

Choose **JESSI Pro** under **Settings → Connection**, then select a method under **KeepAlive** and enable **Keep alive in background**.

- **Jailbreak** and **TrollStore** run the Pro tunnel in a separate process while hosting. Leave **Disable child processes** off so the server can still answer when iOS suspends the interface.
- **Audio** keeps the tunnel in the app and uses silent playback. **Location** uses background location updates with Always permission and falls back to audio if permission is unavailable.

Switching between the separate process and the in-app tunnel reconnects the relay and can disconnect players. Stopping the server, signing out, or quitting JESSI closes the tunnel.

# Building/Miscellaneous extra info

If you would like to build JESSI yourself, it's pretty simple. Install Xcode and Xcode CLI, then run one of the following:

- `scripts/build-ipa.sh` for an ipa for iOS/iPadOS
- `scripts/build-ipa.sh --macos` for an app for macOS

Note: the script currently relies on the __DIAGNOSE_INVALID_DEPLOYMENT_TARGET_AS_ERROR=NO option (literally not even documented by apple lmao) to maintain support for both iOS 14 and support the iPhone Duo properly. In theory, this option probably won't be removed anytime soon, but you never know what bullshittery apple may pull in the future in the name of "security".

We're open to feedback and suggestions for features, so if you have any ideas on how JESSI could be improved feel free to contact us in the discord server. Thank you for using JESSI!
