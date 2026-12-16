# Terminal themes and appearance

Programa reads the themes installed with its embedded Ghostty, Ghostty's standard user theme directories, and any directories configured through `GHOSTTY_RESOURCES_DIR` or `XDG_DATA_DIRS`.

Mac builds using a prebuilt or cached GhosttyKit framework without generated Ghostty resources include **Min Light**, **Min Dark**, and four Catppuccin palettes (Latte, Frappe, Macchiato and Mocha). Additional bundled themes depend on the resources installed by the Ghostty build. The Min palettes follow the [Min Theme](https://marketplace.visualstudio.com/items?itemName=miguelsolorio.min-theme) style. The [Catppuccin files](../Resources/ghostty/themes/.catppuccin-license) match the `iterm2_themes` archive pinned in `ghostty/build.zig.zon`.

Choose separate light and dark themes and a terminal font in **Settings → Terminal**. Background opacity and blur are set with `programa themes set` or in your Ghostty config. Changes apply to every open terminal without relaunching Programa. Choosing **Use Ghostty Configuration** for a theme removes Programa's managed override for that field and returns it to your Ghostty config.

The same settings are available from the CLI:

```bash
programa themes list
programa themes set --light "Catppuccin Latte" --dark "Catppuccin Mocha"
programa themes set --opacity 0.85 --blur --font "JetBrains Mono" --font-size 13
programa themes clear
```

`programa themes` with no subcommand prints the same list as `programa themes list`. `programa themes set` with a name that matches no theme exits with an error and suggests close matches.

All surfaces write the same managed block in `~/Library/Application Support/com.darkroom.programa/config.ghostty`, preserving unrelated directives in that file. Setting one field (e.g. opacity) never disturbs another field Programa already manages there (e.g. theme or font) — but it also never captures a field it doesn't yet manage, even if that field currently resolves to a value from your own raw Ghostty config. Programa only ever writes the specific field you changed.

## Windows

The Windows app resolves the terminal look the same way, without a Settings page or `programa themes` yet:

- With no configuration it matches Ghostty's defaults as the macOS app shows them: JetBrains Mono 13 (bundled, since Windows does not ship it), background `#282C34`, foreground `#FFFFFF`, Ghostty's palette, a block cursor and inverted selection.
- It reads `%USERPROFILE%\.config\ghostty\config` and `config.ghostty` (or `%XDG_CONFIG_HOME%\ghostty\`), so a Ghostty config copied from a Mac works. Supported keys: `theme` (including `light:…,dark:…`, which follows Windows' app mode), `font-family`, `font-size`, `background`, `foreground`, `palette`, `cursor-color`, `cursor-text`, `selection-background` and `selection-foreground`, plus `command` and `initial-command`, the program new terminals start ([Windows behavior](../windows/README.md#windows-behavior)). Files named by `config-file` are not read.
- Themes come from the same bundled catalog, plus `~\.config\ghostty\themes\`.
- `app.terminalTheme` and `app.terminalFont` in `%USERPROFILE%\.config\programa\settings.json` override the Ghostty config, as on macOS.
- `font-size` is in DIPs, which matches macOS points on comparable displays, so a Mac config looks the same size.

Changes apply to new terminals after a relaunch; switching Windows between light and dark re-themes open terminals.

## settings.json

Two independent `app.*` keys manage these settings as configuration in `~/.config/programa/settings.json`:

```jsonc
{
  "app": {
    "terminalTheme": {
      "light": "Catppuccin Latte",
      "dark": "Catppuccin Mocha"
    },
    "terminalFont": {
      "family": "JetBrains Mono",
      "size": 13
    }
  }
}
```

Each key is managed independently — pin `terminalFont` while leaving `terminalTheme` editable in Settings, or the reverse. While a key is present, its corresponding Settings row (or pair of rows, for theme) is read-only. Removing a key restores the value that was active before `settings.json` took ownership of it. Set `terminalTheme` or `terminalFont` to `null` to explicitly inherit your Ghostty configuration for that field while keeping it file-managed.
