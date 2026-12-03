# Third-party notices

Sunset includes third-party software. The full license texts are bundled with the app under `Contents/Resources/Licenses/` and kept in the repository under `Resources/Licenses/`.

## Bundled Python runtime

Sunset ships CPython 3.13.2 from [python-build-standalone](https://github.com/astral-sh/python-build-standalone) release `20250212`.

| Component | License |
|---|---|
| python-build-standalone | MPL-2.0 |
| CPython | PSF-2.0 |
| OpenSSL | Apache-2.0 |
| SQLite | Public domain |
| Tcl/Tk | BSD-style |
| libffi | MIT |
| liblzma / xz | 0BSD |
| mpdecimal | BSD-2-Clause |
| ncurses | X11-style |
| libedit | BSD-3-Clause |
| expat | MIT |
| bzip2 | bzip2-1.0.6 |
| zlib | Zlib |
| libuuid | BSD-3-Clause |
| X11, Xau, XCB | MIT-style |
| Tix | BSD-style |

The upstream license set is in `Resources/Licenses/Runtime/`. Not every upstream component is present in every platform build.

## Python packages

These packages are installed in the bundled Python environment.

| Package | Version | License |
|---|---|---|
| annotated-types | 0.8.0 | MIT |
| anyio | 4.16.0 | MIT |
| atproto | 0.0.75 | MIT |
| certifi | 2026.11.20 | MPL-2.0 |
| cffi | 2.1.1 | MIT-0 |
| click | 8.5.1 | BSD-3-Clause |
| cryptography | 50.0.2 | Apache-2.0 OR BSD-3-Clause |
| dnspython | 2.9.2 | ISC |
| h11 | 0.16.0 | MIT |
| httpcore | 1.0.9 | BSD-3-Clause |
| httpx | 0.28.1 | BSD-3-Clause |
| idna | 3.20 | BSD-3-Clause |
| libipld | 3.5.0 | MIT |
| packaging | 26.3 | Apache-2.0 OR BSD-2-Clause |
| pip | 26.3 | MIT |
| pycparser | 3.12 | BSD-3-Clause |
| pydantic | 2.14.4 | MIT |
| pydantic-core | 2.50.5 | MIT |
| setuptools | 84.2.1 | MIT |
| tlds | 2026102900 | MIT |
| typing-inspection | 0.4.5 | MIT |
| typing-extensions | 4.16.0 | PSF-2.0 |
| websockets | 17.4 | BSD-3-Clause |
| wheel | 0.48.0 | MIT |
| zstandard | 0.25.0 | BSD-3-Clause |

The exact license files shipped in each package's metadata are in `Resources/Licenses/Python/`. This includes licenses for packages vendored by pip and setuptools. The installed package set is pinned in `requirements.txt`.

`certifi` is distributed under MPL-2.0. Sunset ships it unmodified. Its license text and source information are included with its package notice.

## Fonts and adapted code

| Component | License | Notice |
|---|---|---|
| Inter | SIL OFL 1.1 | `Resources/Inter/OFL.txt` |
| Shinigami Eyes integration | MIT | `Resources/Licenses/ShinigamiEyes-MIT.txt` |

The Inter font files remain under the SIL Open Font License. The Shinigami Eyes integration includes adapted code under the MIT license.

## Network services

Sunset uses Bluesky and AT Protocol services, the Skylens public index, the Shinigami Eyes configuration service, and optional translation providers. Those services are not bundled software. Their terms and availability are separate from the software licenses above.
