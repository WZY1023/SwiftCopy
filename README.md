# SwiftCopy

**AI 辅助开发 · AI-assisted development**
项目需求由仓库所有者提出，应用代码和测试由 OpenAI Codex 协助编写。

SwiftCopy 是面向 macOS 的原生文件复制与同步工具，受 FastCopy 的读写调度设计启发。支持 macOS 13 及以上，构建包含 Intel 和 Apple 芯片架构。[FastCopy 官方文档](https://fastcopy.jp/help/fastcopy_cn.htm)

## 安装和使用

在 [GitHub Releases](https://github.com/WZY1023/SwiftCopy/releases) 下载压缩包，解压后将 `SwiftCopy.app` 拖到「应用程序」。发布包采用本地签名。

1. 选择或拖入源项目和目标文件夹。
2. 选择差异复制、仅复制缺失项、仅复制更新项、全部覆盖、镜像同步或移动。
3. 点击「扫描并预览」。确认明细后再执行。镜像同步会把目标文件夹中的多余项移入废纸篓。

## 传输设置

- **自动**根据物理磁盘关系选择读写策略。识别到同一机械盘时分批读写，独立磁盘或 SSD 可以并行读写。
- **分批读写**先填充缓冲区，再集中写入。**并行读写**由两个线程通过有界队列交接。也可以选择**系统复制**。
- 缓冲上限可选 16、64、128 或 256 MiB。分批和并行模式可请求 macOS 减少大文件的系统缓存占用。
- 同卷 APFS 可优先克隆。小文件和稀疏文件的数据复制交由 macOS 处理。
- 启用 SHA-256 校验时，程序先比对临时文件和源文件，再发布到目标位置。取消或失败时，尚未发布的覆盖项保留原目标文件。

## 构建与测试

需要 macOS、Xcode Command Line Tools 和 Python 3。

```sh
./build.sh
./test.sh
```

应用与 ZIP 生成在 `build/`。测试覆盖差异复制、校验、镜像同步、移动、分批与并行读写、取消、稀疏文件和元数据保留。基准测试入口在 `Tools/Benchmark.swift`。

1.1 的测速在 macOS 13.7.8 的 Intel Mac 上完成。跨分区测试使用同一个磁盘镜像上的两个 HFS+ 分区，其他场景使用内置 APFS SSD。实体机械盘、两块独立实体盘及 FAT32、exFAT 的性能仍待实测。
