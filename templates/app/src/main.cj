package __APP_NAME__

import cangwu.core.*
import cangwu.ui.*

/* 苍梧应用入口：窗口 + 默认视图（自定义视图见 examples\counter） */
main(args: Array<String>): Int64 {
    let app = App(WindowSpec(title: "__APP_NAME__", width: 900.0, height: 640.0))
    println("[__APP_NAME__] window created, close it to exit")
    return app.run()
}
