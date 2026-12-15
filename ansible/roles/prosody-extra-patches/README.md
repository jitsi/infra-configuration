# prosody-extra-patches

A hook for changes to Prosody that a deployment adds on its own. The role has no tasks in this repository.
It has two files, and each file is a list of tasks that is empty here:

| File | Included | Use |
|---|---|---|
| `tasks/install.yml` | After the Prosody package is installed and `roles/prosody/tasks/patches.yml` has run. | Change the installed Prosody files, for example apply a patch. |
| `tasks/configure.yml` | Before the Prosody config templates are rendered. | Change the files that the templates read. |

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
