# DisplayGuard

DisplayGuard is a macOS menu bar app for MacBooks sharing an external monitor with another device. It brings windows and the pointer back to the built-in display when you switch inputs, then restores the window layout when you switch back.

一台显示器接两台电脑时，切换输入源后，macOS 可能仍把窗口和鼠标留在看不见的扩展桌面上。DisplayGuard 在菜单栏运行。切走时，它将普通窗口和指针收回 MacBook 内屏。切回时，它恢复窗口布局并放开鼠标。程序保留原有的屏幕排列、分辨率和亮度，输入源仍由你在显示器上切换。

## 运行条件

- 0.2.1 面向 Apple 芯片 MacBook，最低系统版本为 macOS 13。需开盖使用一块独立扩展屏。合盖、镜像或多块外屏时会暂停。
- 显示器及连接链路需支持 DDC/CI 读取。校准向导会检查两路输入能否稳定区分。输入编号不变时，程序会尝试比较画面时序。
- 移动窗口需要 macOS 辅助功能权限。编译需要 Xcode 命令行工具，可用 `xcode-select --install` 安装。

## 从源码开始

```bash
git clone https://github.com/b0o0wen/DisplayGuard.git
cd DisplayGuard
bash Install.command --check
```

仓库提供源码。上面的预检在 `source/build/` 编译并运行内置自检，不会安装应用或更改权限。要测试真实的显示器并安装，请在同一目录运行以下命令。

```bash
bash Install.command
```

### 校准与安装

1. 让外屏显示 Mac。如果之前手动收回过，请在菜单栏的显示器图标里先选「恢复外屏布局」。等待恢复完成。
2. 把终端放在内置屏。确认外屏显示 Mac，按回车采集第一组读数。
3. 用显示器按键切到另一台设备，等画面稳定 5 秒，按回车。再切回 Mac，等画面稳定 5 秒，按回车。每次等终端出现下一步提示再操作。
4. 若提示已验证，检查两个读数，再按回车确认安装。届时才会备份原应用，安装到 `~/Applications/DisplayGuard.app`，保存该屏幕的校准并设置登录启动。输入 `q` 后回车可取消。
5. 新版使用本地临时签名。升级会重建 DisplayGuard 自己的辅助功能记录。请在「系统设置 → 隐私与安全性 → 辅助功能」中重新打开 DisplayGuard。菜单栏选择「查看运行状态」，应显示 0.2.1、已授权、已校准及对应读数。授权后进程会重启一次。
6. 用一个普通窗口验证。把窗口和指针放在外屏，切到另一台设备，等几秒看它们是否都回到内屏。再切回 Mac 看窗口是否归位、指针能否跨屏。

如果向导找不到稳定的差异，会在安装前退出，保留原应用和授权。请确认两台设备都能正常显示，并在画面稳定后采样。如果使用转接器或扩展坞，可尝试直连。两路读数始终相同时，程序无法可靠判断切换。

## 使用和重新校准

| 菜单栏操作 | 效果 |
| --- | --- |
| 收回窗口和鼠标 | 立即收回。自动迁移开启时持续纠正鼠标越界，并补迁新窗口 |
| 恢复外屏布局 | 先放开鼠标，再恢复窗口。没有窗口也能解除限制 |
| 只找回鼠标 | 只带回外屏上的指针一次 |
| 暂停自动迁移并放开鼠标 | 停止自动操作，保留布局记录。此时手动收回只操作一次 |
| 恢复自动迁移 | 根据当前读数重新判断 |
| 校准输入源 | 在同一块外屏上重新学习两个输入的读数 |

每台 Mac 保存一组校准。给新外屏校准后，会替换旧配置。更改分辨率、刷新率或另一台设备之后，若出现「等待校准值连续匹配」，请检查「查看运行状态」。

在「校准输入源」中选第 1 步采集 Mac，再切到另一台设备选第 2 步。输入编号可区分时会直接保存。若提示需要复核时序，切回 Mac 后选第 3 步。请在 5 分钟内完成，每次都等画面稳定后再采样。短暂断连不会清除同一块屏的第一步读数。验证失败保留上次配置。

## 如何判定

- 每次采样需要三个一致的有效回复。优先采用确实改变的输入编号 `0x60` 或 `0xF4`。否则比较 [DDC/CI 的画面时序读数](https://www.ddcutil.com/getvcp_known_u3011_output/)，包括用四个数据字节合并的行频 `0xAC` 和辅助值 `0xAE`。某些屏的 `0xAE` 单位不标准，只比较原始值。
- 行频允许 100 Hz 浮动，两种输入至少要差 500 Hz。辅助值允许浮动 5，至少要差 50。时序校准绑定外屏标识、分辨率和刷新率。如果两台设备后来输出相同时序，就可能无法区分。
- 默认约每秒读一次。已校准时，连续两次读到对应值才切换。未识别的第三个值、读不到数据和显示模式变化都不会触发窗口迁移。一次读数缺失会中断计数，连续四次无法判断会放开鼠标，保留窗口位置记录。锁屏、合盖、睡眠、镜像或多外屏时暂停并放开鼠标。
- 若清除校准，回到旧版的应答推断方式。仅当显示器曾经有应答、切走后持续无应答时，这种方式才有用。正常连续四轮无应答、刚启动或唤醒后连续八轮无应答才收回。通信故障也可能造成误判。

## 使用边界与数据

- 鼠标本来就在内屏时不动。若正在拖动，等松开再带回。收回期间约每秒检查 60 次，越界时纠正，可能短暂越界。切回时鼠标留在手边，不监听键盘、不保存指针轨迹。
- 全屏窗口跳过，最小化窗口在切走期间展开后再补迁。应用不允许移动、窗口尺寸受限、多个桌面空间或窗口已重建都可能影响恢复。
- 本机 `~/Library/Application Support/DisplayGuard/state.json` 保存校准及待恢复窗口的进程、标题和位置。不要公开上传该文件。日志在 `~/Library/Logs/DisplayGuard/displayguard.log`。显示器读取使用 macOS 私有 IOKit 接口，系统升级后可能需要适配。
- 备份在 `~/Library/Application Support/DisplayGuard/Backups/`。要退回旧版，请先恢复布局，把备份解压到独立目录，进入该目录运行 `DisplayGuard.app/Contents/MacOS/DisplayGuard setup`，按提示授权并在菜单栏清除新版时序校准。

## 命令和卸载

```bash
DG="$HOME/Applications/DisplayGuard.app/Contents/MacOS/DisplayGuard"
"$DG" status     # 查看状态
"$DG" sample     # 0.2.1 读取当前输入编号和时序
"$DG" list       # 预览待迁移窗口
"$DG" toggle     # 收回或恢复，可绑定到快捷指令
"$DG" cursor     # 只找回鼠标
"$DG" move       # 收回窗口和鼠标
"$DG" restore    # 放开鼠标并恢复布局
"$DG" pause      # 暂停
"$DG" resume     # 恢复自动判断
```

卸载前请先恢复布局，再执行 `"$DG" uninstall` 停止进程并移除登录项。保留应用、备份和记录。

## 验证与源码

在仓库根目录运行以下命令。测试会重新编译，并检查输入识别、指针边界、窗口迁移和安装时的状态保护。测试不安装应用或移动真实窗口。

```bash
bash source/tests/run.sh
# 可选，连接真实显示器后只读采样
./source/build/DisplayGuard.app/Contents/MacOS/DisplayGuard sample
```

主要实现位于 [source/src](source/src)。输入采样和校准见 [InputSource.m](source/src/InputSource.m)，调度见 [Watcher.m](source/src/Watcher.m)，鼠标与窗口控制分别见 [Pointer.m](source/src/Pointer.m) 和 [WindowEngine.m](source/src/WindowEngine.m)。[DDC.m](source/src/DDC.m) 的请求时序参考了 [m1ddc](https://github.com/waydabber/m1ddc) 的做法。
