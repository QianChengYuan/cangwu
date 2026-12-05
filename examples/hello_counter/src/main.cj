package hello_counter

import cangwu.core.*
import cangwu.ui.*
import cangwu.ffi.*

/*
 * 示例：Hello Counter（库化验证）
 * 依赖本仓库根模块 cangwu（路径依赖），仅通过公开 API 使用框架。
 */
main(args: Array<String>): Int64 {
    println("苍梧示例 — Hello Counter，C ABI v${abiVersion()}")
    let app = App(WindowSpec(title: "Hello, 苍梧示例"))
    let code = app.run()
    println("example exited with code ${code}, closed=${app.isClosed()}")
    return code
}
