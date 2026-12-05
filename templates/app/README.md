# __APP_NAME__

由 `scripts\new-app.ps1` 生成的苍梧 GUI 工程。

## 构建

    $env:CW_LIB_DIR = "<cangwu 根>\native\lib\windows_x86_64_cjnative"
    cjpm build
    .\target\release\bin\main.exe

## 说明

- 依赖通过 `cjpm.toml` 的 `cangwu = { path = "..." }` 指向本地框架仓库。
- 运行时可把 `cw_skia.dll` / `cw_uia.dll` 拷到 `target\release\bin` 启用 Skia 后端与无障碍桥（可选）。
