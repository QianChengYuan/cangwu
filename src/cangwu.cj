/*
 * 苍梧（Cangwu）GUI 框架 —— 模块根包
 * 通过子包提供 API：cangwu.core（元素/布局）、cangwu.ui（App/builder）、cangwu.ffi（internal）。
 */
package cangwu

/** 框架版本（与 cjpm.toml version 保持一致）。 */
public func frameworkVersion(): String {
    return "0.1.0"
}
