![Tab Design showing four custom Tern tabs against a mountain sunset](docs/social-preview.png)

# Tern Plugin: Tab Design

Give each Tern tab its own icon and background. The whole tab shares one design, even when you split it into panes. Your design stays with the tab when you rename it, switch layouts, or restart Tern.

![Horizontal tabs showing a mountain sunset on Roadmap and yellow hazard stripes on Deploy](docs/screenshots/horizontal.png)

## Ask Carly

Press ⌘ twice and describe the look you want. Say “this tab” or name several tabs in one request.

> Give Roadmap a compass and a mountain sunset. Give Deploy a warning sign and yellow stripes on black.

<p align="center">
  <img src="docs/screenshots/vertical.png" width="458" alt="Tern sidebar with a mountain landscape for Roadmap, black and yellow stripes for Deploy, a teal grid for Metrics, and lilac dots for Notes">
</p>

For better artwork, try a model with stronger visual design skills in **Settings → Carly**.

## Edit or reset the selected tab

Press **⌘K** and search for **Tab appearance**. Choose **Edit** to preview changes or **Reset** to restore both defaults immediately.

![Search for tab appearance. Edit opens the editor. Reset immediately restores the default icon and background.](docs/screenshots/palette.png)

Drop an image into the editor or click the drop zone to pick a file. You can also pair an emoji with a color or pattern. Click **Apply** to save.

![The macOS editor showing the Icon and Background controls side by side, each with a live Roadmap preview](docs/screenshots/editor.png)

## Get started

This package contains [Tab Design](https://github.com/cmd8/tern-tab-design) v2.0.1. Install one copy only. Both use the plugin ID `tab-appearance`.

```sh
tern plugin install github.com/duzui300/tern-plugins/plugins/tab-appearance
```

The editor requires macOS and Apple's Command Line Tools. Tern saves your choices and imported images locally. Closing a tab removes its saved style.

[Setup and requirements](docs/reference.md#install) · [Carly API](docs/reference.md#carly-api) · [Development](docs/reference.md#development)
