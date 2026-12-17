# AWC modules

Each file here describes one part of AWC. The Modules tab and the Wiring board in the AWC window
are built from these files, so a new part appears without any change to AWC's code:

- **Modules tab:** every file is listed, with whether it is installed and running, and an
  **Install** button.
- **Wiring board:** each installed module gets a box in its column. Each wire a module declares
  appears once both of its ends are installed.

`Set-AWCModule.ps1 -Action List` checks every module. `Set-AWCModule.ps1 -Action Install -Id <id>`
installs one. The window uses both.

To add a module, copy the file that is closest to what you want, change it, and press
**Check again** on the Modules tab.

## Fields

| Field | Meaning |
|---|---|
| `id` | Short name, used in wire ids (`webui`, `mem0`). |
| `name` | The name shown on the board and the Modules tab. |
| `role` | One line under the name. `{model}` becomes the model from wiring.json. |
| `role2` | Optional second line. It gives the box extra height. |
| `about` | A sentence or two on what it does, shown on the Modules tab. |
| `column` | Where its box goes: `model` (left), `app` (middle; the apps call the other parts for the model), or `service` (right). |
| `order` | Its position in the column, from the top. |
| `board` | `false` keeps it off the board (for plumbing nobody needs to see). |
| `core` | `true` if AWC cannot work without it. |
| `size` | Roughly how much it downloads, shown before installing. |
| `install` | How to install it (see below). |
| `detect` | How to tell it is installed: `{"container": "name"}`, `{"image": "name:tag"}`, or `{"file": "path in the AWC folder"}`. |
| `health` | `{"url": "..."}`: an address that answers when it is running. |
| `open` | The page the **Open** button opens. |
| `after_install` | What the person does next, shown before and after installing. |
| `wires` | The wires from this module to others (see below). |

### install

| `how` | Other fields | What happens |
|---|---|---|
| `compose` | `file`, `services`, optional `profile`, `plug_in` (plugs to connect once installed), `build` (build first), `start: false` (create but do not start), `volumes` (create first) | `docker compose -f file up -d services` |
| `script` | `script` | Runs a PowerShell script from the AWC folder. Its output goes to `runtime\module-install.log`. |
| `link` | `url`, `note` | Opens a download page. Used for programs installed outside Docker. |

### wires

```json
"wires": [
    { "id": "webui-search", "to": "searxng" },
    { "id": "webui-model", "to": "llamacpp", "fixed": true, "title": "Open WebUI and the model",
      "summary": "What the wire does, in one sentence.",
      "test": { "container": "awc-chat-openwebui", "url": "http://host.docker.internal:11435/health", "name": "Open WebUI reaches the model" } }
]
```

- **from:** a wire runs from this module to `to`. A new module can plug itself into an existing one with `"from"`. For example, Voice declares `{ "id": "webui-voice", "from": "webui", "to": "voice" }`.
- **A plug** (no `fixed`) is a wire that can be plugged in and pulled out. Its id must be a plug in
  `wiring.json`, and `Set-AWCWiring.ps1` must know how to connect it.
- **A built-in wire** (`"fixed": true`) has a padlock and cannot be pulled out.
- **Testing a wire:** **Test this wire** runs the `test` from inside `container`, so the check
  travels the same path the app uses. Any answer from `url` passes. The built-in wires to the model engine
  have their own tests in `Set-AWCWiring.ps1`.
