# prosody-extra-patches

A hook for changes to Prosody that a deployment adds on its own. The role has no tasks in this repository.
It has two files, and each file is a list of tasks that is empty here:

| File | Included | Use |
|---|---|---|
| `tasks/install.yml` | After the Prosody package is installed and `roles/prosody/tasks/patches.yml` has run. | Change the installed Prosody files, for example apply a patch. |
| `tasks/configure.yml` | Before the Prosody config templates are rendered. | Change the config templates (`roles/prosody/templates/*.j2`) before they are rendered. |

## Where it runs

- `roles/prosody/tasks/main.yml`: image build, shard boot and `configure-standalone.yml`. `install.yml` runs when
  `prosody_install_flag` is true. `configure.yml` runs when `prosody_configure_flag` is true.
- `tasks/update-standalone-stage.yml`: `update-standalone.yml`. It does not run the prosody role. The two files run at
  the same two points.

## How to use it

A repository that is copied over this one (a customizations repository) puts its own `tasks/install.yml` and
`tasks/configure.yml` in `ansible/roles/prosody-extra-patches/`. The copy replaces the empty files. It can add other
files to the role (patch files, other task files). Without such a copy the role does nothing.

The role reads no variable. A replacement file decides when it acts.

## Rules for a replacement file

- **Templates are on the controller.** `configure.yml` runs before the templates are rendered. The templates are files of
  this repository on the machine that runs Ansible. A task that changes them needs `delegate_to: localhost` and
  `become: false`. Without it the task runs on the target host and changes nothing that the render reads.
- **Handlers.** After a task that changes an installed Prosody file, notify `Reload prosody`. In the prosody role it
  restarts Prosody. Without the notification, a rerun of `configure-standalone.yml` on a live host can leave the change
  on disk and not loaded.
- **`update-standalone.yml`.** The hook runs there while the services are up. Do not restart a service from a hook task.
  A handler that a hook task notifies must also exist in `update-standalone.yml`: a missing handler stops the play
  after the Prosody package is already replaced on disk. `Reload prosody` exists there. It does nothing in that
  playbook, because `update-standalone-restart.yml` restarts Prosody when a file that it runs from is newer than its
  start (a patched file counts).
