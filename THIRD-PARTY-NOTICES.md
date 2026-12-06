# Third-party software

Topwork itself is under the GNU General Public License, version 3 (see [LICENSE](LICENSE)).
The app bundle also contains the following software, each under its own licence. The full
texts are in [licenses/](licenses/) and inside the app in `Contents/Resources/licenses`.

| Software | How it is included | Licence | Text |
| --- | --- | --- | --- |
| [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer) (main branch, commit 7b0f9d6) | Linked into the app, with the changes in `patches/` | MIT | [virglrenderer-COPYING.txt](licenses/virglrenderer-COPYING.txt) |
| [libepoxy](https://github.com/anholt/libepoxy) | `Contents/Frameworks/libepoxy.0.dylib`, from Homebrew | MIT | [libepoxy-COPYING.txt](licenses/libepoxy-COPYING.txt) |
| [MoltenVK](https://github.com/KhronosGroup/MoltenVK) | `Contents/Frameworks/libMoltenVK.dylib`, from Homebrew | Apache 2.0 | [MoltenVK-LICENSE.txt](licenses/MoltenVK-LICENSE.txt) |

MoltenVK in turn contains other open-source components (among them SPIRV-Cross); see its
repository for their notices.

The files in `patches/` are changes to virglrenderer and are offered under virglrenderer's
MIT licence, so that they can go upstream.

Ubuntu images are downloaded from Canonical's servers when a virtual machine is created.
They are not part of this repository or of the app.
