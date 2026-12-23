# Configma
Configma is a powerful yet incredibly simple and efficient config files manager. Main focus is on simplicity, reliability, and ease of use.

# Features
- User-Friendly and Minimalistic:
Configma is built with simplicity in mind. Its minimalistic design makes it easy to use, even for beginners.

- Easy Git Integration:
Configma can be easily used with git for even more convinience.

- Small codebase:
There is very little code in this project. Managing config files in a very complex way seems like an overkill. But manually managing them is a pain. So configma provides a nice middleground.

- Configma add:
Adding files or directories to Configma is a breeze with `configma add <file / dir>`, which moves the specified file or directory into the repository directory mentioned in the Configma config file and symlinks it to the original location. The tool doesn't rely on a separate database; instead, it cleverly uses the files and directories in the repository to symlink them at the correct locations.

- Directory stub files:
Configma uses a '.configma.stub' file placed within symlinked directories to differentiate directories added to Configma from individual files. Using this approach, Configma avoids the need for a separate database, maintaining its lightweight design. 

- Configma remove:
Removing files from Configma is just as straightforward with `configma remove <path>`. Whether the path points to a file within your configs or the repository, Configma handles it correctly. This command restores the files/directories from the repository to their original places in your system, making management effortless.

- Modules:
A Module is set of files that can be overriden by modules with higher precedence. simply mentioning a module after another in config.zon gives the later module higher precedence. `configma sync` will figure out what files need to be synced and generate the correct symlinks for you.

- Profiles:
Profiles enable users to consolidate config files from various systems into a single repository. A Profile is just a collection of multiple modules. The currently applied profile data is stored in the '~/.config/configma/profile.active.zon' file, allowing users to seamlessly switch between profiles on each system using the `configma switch-profile <name>` command.

- Force sync:
Worried about data loss? The -f flag enables you to force sync or apply a config profile, moving your current configs to a temporary directory to safeguard against accidents.


# How to use
### Example config
~/.config/configma/config.zon
```zig
.{
    // this is treated as the default source of modules unless specified
    // i recommend using a separate directory for configma modules in your dotfiles repo
    .repo = "~/.dotfiles/configma",

    // These are profiles. very handy if you have multiple devices, or if you like to rice your system
    // switching profiles will allow you to quickly switch your rice configurations
    .profiles = .{
        .{
            .name = "my-laptop",
            // modules specified later have higher precedence.
            // modules with higher precedence will override files from other modules in case of a conflict
            // NOTE: you need to at least create a directory for each module specified here.
            //  configma will complain if it does not find any of the mentioned modules
            //  for example, here you need to create the directory '~/.dotfiles/configma/env'. after this,
            //  you can just use configma cli commands.
            .modules = .{ "env", "private-env", "tools" },
        },

        // your desktop may use different modules than your laptop. so you can simply create a separate
        // profile for your desktop.
        // here, 'games' module may contain any configuration needed for game runners or even game savefiles.
        .{
            .name = "my-desktop",
            .modules = .{ "env", "private-env", "env-desktop", "tools", "games" },
        },
    },

    // this is an example of a module from a source outside your dotfiles repo
    // this is useful in cases where you don't want to upload your private secrets to github.
    // module sources do not need to be a git repo.
    // NOTE: `.path` points to the directory parent to your module.
    //   In this case configma will look for '~/.dotfiles-private/configma/env-private'
    .modules = .{
        .{ .name = "env-private", .path = "~/.dotfiles-private/configma" },
    },
}
```

### Installation
#### Zig
Clone this repository, navigate to the Configma directory and build with Zig 0.17.
```zsh
git clone https://github.com/thrombe/configma
cd configma
zig build
# the binary is at zig-out/bin/configma
```

`zhottem` is expected next to this repository (`../zhottem`) as a path dependency.

#### Nix
The flake provides a development shell with Zig 0.17 and zls.
```zsh
nix develop
zig build
```

Or run the build directly through the shell:
```zsh
nix develop -c zig build
```

### Create a new profile
Set up a new profile by creating the Configma configuration file.
```zsh
mkdir -p ~/.config/configma
cat > ~/.config/configma/config.zon <<'EOF'
.{
    .repo = "<path>",
    .profiles = .{},
    .modules = .{},
}
EOF
configma new-profile --name <profile name>
configma switch-profile --name <profile name>
```
the repo path is any directory where you would like configma to store your config files in.

### Switch Profiles
```zsh
configma switch-profile --name <profile name>
```

### Add files / directories to current profile
```zsh
configma add --src <path> [-m <module>]
```

### Remove / Restore a file from current profile
Whether the path points to a file within your configs or the repository, Configma handles it correctly. This command restores the files/directories from the repository to their original places in your system. Exactly one of `-m`, `-a` or `-d` must be given.
```zsh
configma remove --src <path> (-m <module> | -a | -d)
```

### Sync changes
Sync any changes made in the repo to the system.
```zsh
configma sync
```

### Autostart
`configma autostart` replaces a session autostart script (e.g. `~/.config/hypr/autostart.sh`).
Entries live in `~/.config/configma/autostart.zon` and run in the order they are written.

```zig
.{
    .entries = .{
        // daemons are started and left running; they don't block the next entry
        .{ .name = "nm-applet", .cmd = .{ "nm-applet", "--indicate" }, .kind = .daemon },

        // oneshots run to completion before the next entry
        .{
            .name = "wallpaper",
            .cmd = .{ "awww", "img", "~/wallpaper.png" },
            .kind = .oneshot,
            // retry until the daemon is ready instead of racing it
            .wait_for = .{ .cmd = .{ "awww", "query" }, .timeout_ms = 5000 },
        },

        .{ .name = "hypridle", .cmd = .{ "hypridle" }, .kind = .daemon },
    },
}
```

Entry fields: `name`, `cmd` (argv) or `shell`, `kind` (`.oneshot` / `.daemon`), `wait_for`,
`delay_ms`, `singleton`, `restart`, `daemonizes`.

```zsh
configma autostart run          # what Hyprland's exec-once calls
configma autostart list
configma autostart status
configma autostart stop --all
configma autostart restart --name hypridle
configma autostart logs --name hypridle
configma autostart edit
configma autostart init
```

Each command gets its own log under `~/.local/state/configma/autostart/<timestamp>/NN-<name>.log`
(with a `latest` symlink). Daemon pids are tracked in `$XDG_RUNTIME_DIR/configma/autostart`.
Failures are logged and ignored by default, so one broken entry does not stop the rest.

In Hyprland, replace the old script with:
```conf
exec-once = configma autostart run
```

# todo
- [ ] template system
  - file names like `configma.zon:my-tag`
  - templates have something like `^!{my-tag}` which get replaced with the contents of that file
- [ ] fzf interface for choosing profiles
- [ ] Simlinks to dirs are followed when moving stuff to the repo. instead they should just be copied
  - util.copyDirContents should have this behavior
- [ ] Add a set-repo subcommand (with -f) that sets the repo path in configma/config.zon
- [ ] keep logs of everything done by configma

