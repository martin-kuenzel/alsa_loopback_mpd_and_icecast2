# alsa_loopback_mpd_and_icecast2
Setting up an ALSA loopback, pipelining it to mpd.service, and then relaying it to icecast2.service: hear any sound of your machine locally and remotely at the same time.

A howto for Debian, Ubuntu and Raspberry Pi OS, with config templates, a script that fills them in and a script that checks the result.

```
program (eg. chromium)
   |  ALSA default device: pcm "multi" from ~/.asoundrc
   +--> real sound card ------------------> speakers
   +--> hw:Loopback,0,0
           |  snd-aloop: played on device 0, recorded from device 1
        hw:Loopback,1,0
           |
        mpd.service --> httpd output, 127.0.0.1:8001  (test stream, no login)
           |
           +--> shout output --> icecast2.service, port 8000, /mpd.ogg
                                    |
                                 listeners with an account
```

On a Proxmox VE host, a script can put all of this into a container: see [Proxmox VE](#proxmox-ve). For any other machine, follow the steps below.

# Setting up an ALSA loopback, pipelining it to mpd.service, and then relaying it to icecast2.service

Run all commands from the root of this repository, as your normal user. Values such as `Loopback` or `/mpd.ogg` are the defaults; adapt them if you change the settings.

## 1. Installing the packages

```
sudo apt install mpd mpc icecast2 alsa-utils
```

If the icecast2 package asks for passwords, choose your own. They can also be changed later (step 6).

The `snd-aloop` module comes with the kernel. Some Ubuntu kernels keep it in a separate `linux-modules-extra-...` package.

## 2. How to determine the sound card

Check for the sound cards available in your system:

```
$ cat /proc/asound/cards
 0 [ALSA           ]: bcm2835 - bcm2835 ALSA
                      bcm2835 ALSA
```

You need the name in `[]`, here `ALSA`. On newer Raspberry Pis it is usually `Headphones`. The number in front can change between boots, so it is not used.

## 3. Filling in the settings

```
install -m 0600 config/loopback.env.example config/loopback.env
openssl rand -hex 24          # generates a password
nano config/loopback.env      # set OUTPUT_CARD and ICECAST_SOURCE_PASSWORD
scripts/render-config.sh
```

All settings are explained in [config/loopback.env.example](config/loopback.env.example). The source password is the one MPD uses to log in to Icecast; without it nothing is rendered.

The script validates the settings and writes the finished files to `build/`. It installs nothing. After changing a setting, run it again and repeat the installation of the affected files. (`-e` and `-o` select another settings file and output directory.)

## 4. Loading the loopback device and creating ~/.asoundrc

```
sudo install -m 0644 build/snd-aloop.modules.conf /etc/modules-load.d/snd-aloop.conf
sudo install -m 0644 build/snd-aloop.modprobe.conf /etc/modprobe.d/snd-aloop.conf
sudo modprobe snd-aloop
cat /proc/asound/cards        # now also lists [Loopback       ]
```

The first file loads the module at every boot, the second one sets the name of the card and gives it the fixed number 7. So it never becomes the default card 0, and its device names (`/dev/snd/*C7*`) stay the same.

> Module options only take effect while the module is being loaded. If snd-aloop was loaded already, or you change the options later, stop all programs that play sound and reload it:
> ```
> sudo systemctl stop mpd.service
> sudo modprobe -r snd-aloop && sudo modprobe snd-aloop
> ```

Now install the ALSA configuration. An existing `~/.asoundrc` is kept as `~/.asoundrc.~1~`:

```
install -m 0644 --backup=numbered build/asoundrc ~/.asoundrc
```

It makes `multi` the default device, which plays everything on both the real card and the loopback card. [ref: ~/.asoundrc](https://raspberrypi.stackexchange.com/a/57801)

> The file has to be in the home directory of the user who runs the sound source (eg. yt, musicplayer), and that user needs access to the sound card (group `audio`). Programs that talk to PulseAudio or PipeWire instead of ALSA may bypass it.
>
> `multi` does not mix: plan for one program playing at a time.

## 5. Setting up the mpd service

Install the two outputs (test stream and Icecast) as a separate file and include it at the end of `/etc/mpd.conf`:

```
sudo cp -p --backup=numbered /etc/mpd.conf /etc/mpd.conf.bak
sudo install -o mpd -g root -m 0400 build/mpd-loopback.conf /etc/mpd-loopback.conf
sudo grep -qxF 'include "/etc/mpd-loopback.conf"' /etc/mpd.conf ||
    echo 'include "/etc/mpd-loopback.conf"' | sudo tee -a /etc/mpd.conf
```

Then open `/etc/mpd.conf` (`sudo nano /etc/mpd.conf`) and remove or comment out every `audio_output { ... }` block with `type "alsa"`. The sound card already gets the sound directly; MPD would play it a second time or feed it back.

MPD also needs access to the audio devices. `id mpd` should list the group `audio`; if it does not:

```
sudo usermod -aG audio mpd
```

## 6. Setting up the icecast2 service

Do not replace `/etc/icecast2/icecast.xml`; edit it. First make a backup, which keeps the restrictive permissions, and show the block to insert:

```
sudo cp -p --backup=numbered /etc/icecast2/icecast.xml /etc/icecast2/icecast.xml.bak
cat build/icecast-mount.xml
sudo nano /etc/icecast2/icecast.xml
```

1. Replace the default `hackme` in `<source-password>`, `<relay-password>` and `<admin-password>`, each with its own password. MPD needs none of them, as the inserted block has its own source login. You need the admin password in step 8.
2. Paste the content of `build/icecast-mount.xml` just before the closing `</icecast>`.
3. If you changed `ICECAST_PORT`, change the `<port>` in `<listen-socket>` too.

Create the file for the listener accounts, in a directory owned by the user that is running Icecast. Otherwise Icecast cannot delete accounts, and does not tell you:

```
sudo install -d -o icecast2 -g icecast -m 0750 /var/lib/icecast2
sudo test -e /var/lib/icecast2/listeners.htpasswd ||
    sudo install -o icecast2 -g icecast -m 0640 /dev/null /var/lib/icecast2/listeners.htpasswd
```

## 7. Finishing it up

Start Icecast first, so that MPD can connect to it:

```
sudo systemctl enable icecast2.service mpd.service
sudo systemctl disable --now mpd.socket
sudo systemctl restart icecast2.service
sudo systemctl restart mpd.service
```

Enabling `mpd.service` also enables `mpd.socket`, which listens on port 6600 on all interfaces, whatever `bind_to_address` in `/etc/mpd.conf` says. MPD has no password by default, so anybody in the network could control it. Without the socket MPD opens the port itself, as configured in `/etc/mpd.conf` (default: `localhost`). Repeat the `disable` line whenever you enable `mpd.service` again.

Add the loopback device to the MPD playlist (once, MPD remembers it) and start playback:

```
mpc add alsa://hw:Loopback,1,0
mpc play                      # plays the first track in the playlist
mpc outputs                   # both loopback outputs enabled, no alsa output
```

> If the playlist already contains other tracks, `mpc clear` empties it first. You could also use graphical tools to control mpd.service, such as gmpc.

Check the setup, then play a sound in any program you like, such as chromium:

```
sudo scripts/check-setup.sh
speaker-test -c 2 -t wav -l 1
```

You should hear it locally and in both streams:

- `http://127.0.0.1:8001/`: the test stream, only on the machine itself. It shows whether the loopback works, independently of Icecast.
- `http://<your server>:8000/mpd.ogg`: the Icecast stream, eg. in VLC or a browser. It asks for an account, see step 8.

Word of advice:
- Some programs (eg. chromium) might get confused and choose the virtual loopback device as sound card, hence blocking mpd.service from accessing it (you won't be able to hear anything in that case).
- mpd.service should in any case be running, playing, and hooked to the loopback device before any sound producing programs are started.

## 8. Managing listener accounts

Log in as `admin` at `http://<your server>:8000/admin/`, then choose *Mountpoint List* and *Manage Authentication* for `/mpd.ogg` to add and delete accounts. The mount only appears while MPD is connected, so start playback first.

To test an account (asks for the password; prints `200` if it works, `401` if not):

```
curl -s -m 3 -o /dev/null -w '%{http_code}\n' -u NAME http://localhost:8000/mpd.ogg
```

## 9. Troubleshooting

`sudo scripts/check-setup.sh` changes nothing and prints no passwords. It checks the installed commands, the loopback card, the services, the reach of MPD's control port, default passwords, file permissions, port conflicts and MPD's outputs. Every `FAIL` or `WARN` comes with a hint. Without sudo, the checks of protected files are skipped. It cannot tell whether sound actually flows.

| Symptom | What to do |
| --- | --- |
| No local sound | Test the card alone: `speaker-test -D output -c 2`. Check `OUTPUT_CARD`. |
| `mpc status` shows an error or MPD is not playing | `journalctl -u mpd.service`. "No such device": is the loopback card there? "Busy": `sudo fuser -v /dev/snd/*` shows who uses it. |
| Nothing listens on port 8001 | MPD opens it only when playback starts: `mpc play` |
| Doubled sound or feedback | `mpc outputs`. MPD remembers outputs that were switched on or off, whatever the config says. Turn off the ALSA one: `mpc disable NAME`. |
| Test stream works, Icecast stream does not | Is the output enabled in `mpc outputs`? Do both sides have the same rendered password? See `/var/log/icecast2/error.log`. |
| `modprobe -r snd-aloop`: module is in use | Stop the programs shown by `sudo fuser -v /dev/snd/*`. |

## 10. Security

- **Nothing is encrypted.** The audio, the listener passwords and the Icecast admin password travel over the network in clear text. Outside a trusted LAN, put Icecast behind a VPN or a reverse proxy with TLS, and keep port 8000 closed to the internet. This howto does not cover that yet, see [BACKLOG.md](BACKLOG.md).
- **The test stream has no login.** It is bound to `127.0.0.1` for that reason. With `HTTPD_BIND` set to a LAN address, everybody there can listen in.
- **MPD's control port 6600 has no password.** Keep `mpd.socket` disabled (step 7) and `bind_to_address` in `/etc/mpd.conf` on `localhost`. Otherwise others in the network can change what is played and streamed.
- **Everything you play is streamed**, including calls and notifications.
- Icecast stores listener passwords as unsalted MD5 hashes, which are easy to crack. Use passwords that are not used elsewhere.
- Passwords are in `config/loopback.env`, `build/`, `/etc/mpd-loopback.conf`, `/etc/icecast2/icecast.xml` and its backups. Keep these unreadable for others. The first two are ignored by git; never commit them. `build/` can be deleted after the installation.

## 11. Extending and testing

The files in `config/templates/` are the single source for all configs; change them there, not in `build/`.

- **New setting:** add it with a comment and default to `config/loopback.env.example`, add a rule to `validate()` in `scripts/render-config.sh`, and use it as `@KEY@` in a template.
- **New template:** put `NAME.in` into `config/templates/`; it is rendered to `build/NAME`. Add `NAME` to the `files` list in `tests/test-render.sh`.

Run the tests, which need neither root nor a sound card and leave the system untouched:

```
tests/test-render.sh          # settings, validation, rendered files
tests/test-check.sh           # check-setup.sh with made-up configurations
tests/smoke-stream.sh         # streams a generated tone through real mpd and icecast2
```

CI also runs `tests/test-pve.sh`: the Proxmox helper with a stubbed Proxmox command line, a real snd-aloop and a real Debian container. As the CI machines have no sound modules, `tests/run-pve-vm.sh` runs it in a throwaway Debian VM; that also works on any x86 machine with KVM and does not change it.

> `tests/test-pve.sh` changes the machine it runs on: it loads kernel modules and writes to `/etc`. Use it on throwaway machines only. It needs root and docker, and refuses to start without `PVE_TEST_MODIFY_HOST=1`.

So the loopback itself is tested, but `~/.asoundrc` together with a real output card is not. Try changes to it by hand, following step 7.

# Proxmox VE

`scripts/pve-create-lxc.sh` replaces the steps above on a Proxmox VE host (8.4 or newer):

- **On the host** it loads `snd-aloop`, now and at every boot (`/etc/modules-load.d/snd-aloop.conf`, `/etc/modprobe.d/snd-aloop.conf`). Nothing else is installed there.
- **In a new container** (unprivileged, Debian 13, started at boot) it installs and configures MPD and Icecast, creates a listener account and starts the stream. The container only gets the devices of the loopback card.

It runs as root on your host, so read it first. In a root shell there:

```
wget -O loopback.tar.gz https://github.com/martin-kuenzel/alsa_loopback_mpd_and_icecast2/archive/refs/heads/master.tar.gz
tar -xzf loopback.tar.gz
cd alsa_loopback_mpd_and_icecast2-master
less scripts/pve-create-lxc.sh scripts/setup-container.sh
scripts/pve-create-lxc.sh
```

It shows what it is going to do and asks before changing anything. Without options it takes the next free id, the storages `local-lvm` (container) and `local` (template), the bridge `vmbr0` and DHCP. For example, with other values:

```
scripts/pve-create-lxc.sh -i 150 -n radio -s local-zfs -t local -b vmbr1 -a 192.168.1.50/24,gw=192.168.1.1
```

`-h` lists all options. Stream settings are read from `config/loopback.env` (step 3), which is created with a random source password if it does not exist; `OUTPUT_CARD` is not used.

At the end the script prints the address of the container. The stream address and the passwords of the listener and the Icecast admin are in a file inside it:

```
pct exec CTID -- cat /root/icecast-credentials.txt
```

Further accounts are managed as in step 8. `pct exec CTID -- /usr/local/sbin/check-setup` runs the checks of step 9. The [security notes](#10-security) apply here too.

## Other containers as sound sources

The new container streams whatever is played on the loopback card, so another container can be the source. Pass the control and playback devices to it, using `--devN` numbers that are free in its configuration, and make the loopback card its default sound device. `OTHER` is its id; run this in the directory of the repository:

```
pct set OTHER --dev0 /dev/snd/controlC7,gid=29,mode=0660 --dev1 /dev/snd/pcmC7D0p,gid=29,mode=0660
scripts/render-config.sh
pct push OTHER build/asound-container.conf /etc/asound.conf --perms 0644
pct reboot OTHER
```

29 is the group `audio` in Debian and Ubuntu; for other systems see `getent group audio` in the container. The user who runs the program has to be in that group.

> Only one program can play at a time, across all containers: the configuration uses a single stream (subdevice 0) of the loopback card and mixes nothing. A second program gets "Device or resource busy" until the first one closes the device.

## Removing it

If other containers use the loopback devices, remove those from them first, as a container does not start when a device is missing: `pct set OTHER --delete dev0,dev1`, then `pct reboot OTHER`. Also delete their `/etc/asound.conf`. Then:

```
pct stop CTID
pct destroy CTID
rm /etc/modules-load.d/snd-aloop.conf /etc/modprobe.d/snd-aloop.conf
modprobe -r snd-aloop
```

Files of these names that existed before were kept with the suffix `.~1~`.

## Limits

- There is no speaker output, only the stream.
- It was tested in CI against a stubbed Proxmox command line with a real Debian container, not on a real Proxmox host.

# License

- Scripts, tests, workflow and configuration: GPL-3.0-or-later, see [LICENSE](LICENSE).
- `README.md`, `BACKLOG.md` and `config/templates/asoundrc.in`: [CC BY-SA 4.0](LICENSE-CC-BY-SA-4.0). The template is adapted from a [Stack Exchange answer](https://raspberrypi.stackexchange.com/a/57801), which is under CC BY-SA too.
