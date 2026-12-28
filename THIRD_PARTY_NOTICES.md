# Third-party notices

HoldPad's own code is MIT-licensed (see `LICENSE`). This file records third-party material that informed or is incorporated in the repository, with its licence and how it was used.

## 1. Kyome22/OpenMultitouchSupport — MIT

Source: https://github.com/Kyome22/OpenMultitouchSupport (`Framework/OpenMultitouchSupportXCF/OpenMTInternal.h`)

**Use:** the names and numeric values of the contact-state enumeration (0–7), and the names/signatures of the MultitouchSupport functions, were taken as *reference* when writing our own declarations in `poc/Sources/CMultitouchShim` and `poc/Sources/PoCCore/TouchTypes.swift`. Our record layout is **not** copied: the two references disagree beyond byte offset 40, so only the fields common to both are interpreted, and they are validated empirically on hardware (docs/FEASIBILITY.md, docs/MACOS_APIS.md). No source files are included; it is not a dependency.

```
MIT License

Copyright (c) 2019 TakutoNakamura

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
*(Standard MIT text; the copyright line is as shown in that repository's LICENSE file, read 2026-12-24.)*

## 2. lillodipiazza/middleclick — MIT

Source: https://github.com/lillodipiazza/middleclick (`MiddleClick/MultitouchSupport.h`, `MiddleClick/MultitouchBridge.m`)

**Use:** reference for the second, conflicting `MTTouch` declaration, for the observation that macOS 26 may have changed the record layout, and for the thread-safety pattern of unregistering before clearing the callback. No source files included; not a dependency.

```
MIT License

Copyright (c) 2026 lillo

(Permission notice and warranty disclaimer identical to the MIT text above.)
```

## 3. Not used (recorded so nobody adds them by accident)

- 01wil/OpenGestures — **GPL-3.0-or-later**. Concepts only; no code copied, translated or ported. See docs/LICENSE_AUDIT.md.
- artginzburg/MiddleClick, JitouchProject/Jitouch — GPL-3.0. Not used.

## 4. Planned (not yet incorporated)

- $1 Unistroke Recognizer / Protractor — New BSD (3-clause), © 2007–2012 Jacob O. Wobbrock, Andrew D. Wilson, Yang Li. To be implemented from the published algorithm in Phase 5; the BSD notice and paper citation will be added here when any text/structure is adapted.
