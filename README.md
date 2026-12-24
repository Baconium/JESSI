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
- Automatic server backups
- Server memory allocation slider
- Easy to use server creator, with support for several server softwares
- A file manager that allows you to easily manage several servers
- Network tunneling via JESSI Pro and playit.gg, plus UPnP support
- Integrated mod, modpack, resource pack, and datapack downloading via Modrinth and CurseForge
- Automatic resource pack merger
- Keep alive, run the server in the background even with the screen off
- Server config GUI

## JESSI Pro

JESSI Pro is currently in beta, though it should be fully released s0n™. JESSI Pro serves as a way for me to make at least some money from all the work I've put in on making JESSI, though this does **not** mean that the majority of new features will be locked behind JESSI Pro. The only features that will require JESSI Pro are features that cost me money to maintain. JESSI Pro's backend is also [fully open source](https://github.com/Baconium/JESSI-Pro), and you are more than welcome to self host it for free if you wish. **JESSI will always remain as primarily free. You are not required to purchase JESSI Pro.** (While in beta, JESSI Pro isn't purchaseable anyways. It also will not be a subscription service.)

As for using JESSI Pro's features, there are currently two, tunnelling (similar to playit, slightly better though) and cloud server backups. Tunnelling through JESSI Pro is inherently more streamlined than tunnelling through playit, as I control both the tunnelling client *and* backend rather than just the client. By default, JESSI Pro will always use the relay, though if the "Always use relay" option is disabled in settings, it will automatically set up the fastest connection between JESSI and Minecraft. **Only disable always use relay if you are okay with whoever connects to your server seeing your IP.** You can also open up to 5 ports for any mods that require extra ports to be open, such as Geyser or Simple Voice Chat. For Minecraft 1.3 and later, you only need your JESSI Pro server address, for 1.2.x and earlier, you will also need the port (shown automatically).

Cloud server backups basically just automatically back up your automatic backups to JESSI Pro. All of your data is encrypted with your JESSI Pro password, and is only ever encrypted or decrypted on device.

# Building/Miscellaneous extra info

If you would like to build JESSI yourself, it's pretty simple. Install Xcode and Xcode CLI, then run one of the following:

- `scripts/build-ipa.sh` for an ipa for iOS/iPadOS
- `scripts/build-ipa.sh --macos` for an app for macOS

Note: the script currently relies on the __DIAGNOSE_INVALID_DEPLOYMENT_TARGET_AS_ERROR=NO option (literally not even documented by apple lmao) to maintain support for both iOS 14 and support the iPhone Duo properly. In theory, this option probably won't be removed anytime soon, but you never know what bullshittery apple may pull in the future in the name of "security".

We're open to feedback and suggestions for features, so if you have any ideas on how JESSI could be improved feel free to contact us in the discord server. Thank you for using JESSI!
