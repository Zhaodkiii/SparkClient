# 档案助手

[Cartoon Doctor Character](https://mint.gg/free-3d-models/cartoon-doctor-character) · Mint · [CC0](https://creativecommons.org/publicdomain/zero/1.0/) · 2026-12-26

Doctor.glb 为原始静态模型，SHA256 为 7c09c611a9b7db5d2f61dccac6373b4179d47392ddf8e166e3f8f318a8c90158。仅打包导出的 USDZ 和透明预览图。项目根目录用 Blender 5.3.1 执行以下命令重建。

    blender -b --factory-startup --python Design/ArchiveDoctor/build.py

家庭成员形象来自同一模型库，适用相同许可。

- [Woman](https://mint.gg/free-3d-models/cartoon-woman-character) · CC0 · SHA256 `6ab2555e65849cd130020210065edb91e2690cc0bd943dca032fb6160cbcd3ec`
- [Man](https://mint.gg/free-3d-models/cartoon-man-character) · CC0 · SHA256 `302cf2c7d8bed970f0506bddd2b4b68734179c6460178921b50854ee939f16a3`
- [Boy](https://mint.gg/free-3d-models/cartoon-little-boy-character) · CC0 · SHA256 `e34efd69a0bbdc6c2d3c079818f27980d08ee9e390a5d7c1daa78f5b110289ab`
- [Girl](https://mint.gg/free-3d-models/cartoon-little-girl-character) · CC0 · SHA256 `687dfaaf7609e3d6ecf3eba0eb527764291a22d1d795571b57695d57448cc555`
- [Grandpa](https://mint.gg/free-3d-models/cartoon-grandpa-character) · CC0 · SHA256 `d10c0160a93e317a18d2e75c0cb33ded16532586be8389026ce5e1cc5f9e2381`
- [Grandma](https://mint.gg/free-3d-models/cartoon-old-woman-character) · CC0 · SHA256 `3d8dcbe1f1a40988ae566d8b6390a3077cee804ca1c9b0e27aa2a1863d1793b3`

## 模拟器验收

使用独立测试包与虚拟成员，在 iPhone 17 Pro 模拟器上渲染正式档案组件。页面只用透明预览图，点击人物才在后台载入 USDZ。七款模型均已通过场景解析，查看器已验证医生模型正面初始视角。

|成人|儿童|长者|三维查看器|
|---|---|---|---|
|![成人](QA/Adult.png)|![儿童](QA/Child.png)|![长者](QA/Senior.png)|![医生](QA/Viewer.png)|

默认按已填出生日期和性别选形象，未满 18 岁对应儿童，65 岁起对应长者。生日缺失时按成人展示，性别未知时显示医生。切换形象通过账号和成员编号隔离，仅保存在本机，不改变档案。选择“跟随档案”恢复自动选择。
