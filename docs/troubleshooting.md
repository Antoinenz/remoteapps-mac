# Troubleshooting

Find your symptom; no need to read from the top.

## Can't connect to the PC

First check that the PC accepts remote desktop at all: try Microsoft's Windows App. If that fails
too, the problem is on the PC or the network, not in remoteapps.

1. **Windows edition**: Pro or Enterprise. Home can't host remote desktop.
2. **Remote Desktop is on**: Settings → System → Remote Desktop (or the PowerShell in the README).
3. **Address**: the PC's LAN address, its Tailscale 100.x address, or its name. Not `localhost`.
4. **Reachable**: on the Mac, `nc -vz <address> 3389`. With Tailscale, both machines must be online.
5. **Port**: 3389 unless someone changed it. Some networks block it.

## Wrong user name or password

- Local accounts: `PCNAME\user` or `.\user`. Domain accounts: `DOMAIN\user`.
- Microsoft accounts: sign in with the account's email address and password (not the PIN).
- Windows refuses remote sign-in for accounts without a password. Set one first.

## Connects, then drops straight away or keeps reconnecting

Usually **the account is already signed in** somewhere else: at the PC itself, or in another
remote desktop app. RemoteApp needs the account free of a desktop session.

1. Sign out of that session (sign out, not disconnect), or
2. use a separate account for remoteapps, with `remote/single-session.reg` imported.

## The program list is empty, or programs don't open

1. Import `remote/enable-remoteapp.reg` as an administrator and restart Windows.
2. Run `remote/diagnose.ps1` on the PC (as an administrator). It checks Remote Desktop, the
   firewall, sessions and the RemoteApp policy. Remove anything private before sharing its output.

## Typing Chinese, Japanese or Korean

Use the Mac's input method: the candidate window appears on the Mac and the finished text goes
to the program. Keep **English (US)** as the PC's default keyboard so Windows doesn't compose it again.

## Blurry text

Text is drawn at 2×. Reconnect after changing displays or display scaling, so the session matches.

## Several displays

remoteapps sends the Mac's display layout when it connects, and reconnects by itself when the
layout changes.

## Security

- Don't expose port 3389 to the internet. Use Tailscale, WireGuard or another VPN.
- Give the account a strong password.
- remoteapps keeps passwords only in your Mac's Keychain and sends nothing anywhere else.

## Uninstall

```bash
rm -rf /Applications/remoteapps.app ~/Applications/remoteapps \
  ~/Library/Application\ Support/remoteapps ~/Library/Logs/remoteapps
defaults delete com.antoinenz.remoteapps
```

Saved passwords are in Keychain Access: search for `remoteapps` (or `com.pstsc.agent` from older builds).

## Still stuck?

Open an [issue](https://github.com/Antoinenz/remoteapps-mac/issues) with your macOS and Windows versions,
how the Mac reaches the PC (LAN, VPN, Tailscale), the steps, and the diagnostics from
**Save Diagnostics…** in the app menu.
