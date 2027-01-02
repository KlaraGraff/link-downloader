---
paths:
  - "app/**"
  - "pan/**"
  - "android/**"
  - "tools/**"
  - ".github/**"
  - "main.py"
  - "README.md"
  - "apple/patches/**"
---
# Changing upstream files

Register any change to a file that exists upstream, and any new file outside `apple/` and `ios/`, in `apple/patches/PATCHES.md` and `patches.json`. Update those two only in the last commit of the branch. Then run:

```bash
python apple/patches/check_upstream_boundary.py --base <commit> --check-budgets
```

`<commit>` is the upstream release named by `base_ref` in `patches.json`. This fork has no tag for it; for `v2.9.9.3` use `5e2d86da` (a shallow clone needs the full history first).
