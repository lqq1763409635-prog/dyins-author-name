# DYAuthorName.dylib

配套 DYins 使用的小插件。保存无水印视频到相册时，把视频的原始文件名设置成：

```
抖音号: <作者抖音号> · 抖音用户: <作者昵称> · 发布时间: <yyyy-MM-dd HH:mm:ss>
```

在 iOS 相册里打开视频、上滑查看信息时，日期下方带 iCloud 图标的那一行
显示的就是原始文件名，所以效果和截图一致。

- 不修改视频内容，不重新编码，不影响画质。
- 不修改相册日期，顶部日期仍是保存日期，发布时间写在文件名里。
- 只在抖音（`com.ss.iphone.ugc.Aweme` 开头）里生效。

## 作者信息从哪来

保存瞬间按顺序尝试：

1. 从当前页面控制器取 `currentVisibleAwemeModel` / `currentAwemeModel` /
   `awemeModel` 等模型，读 `author.nickname`、抖音号和 `create_time`；
2. 最近 5 分钟内解析接口返回的**单条**作品 JSON 里的 `author` 和 `create_time`。
   信息流那种包含多条作品的响应会被忽略，避免作者张冠李戴。

两种都取不到时，文件名保持原样，不影响 DYins 正常保存。

## 编译

需要 Mac + Xcode：

```bash
chmod +x build.sh
./build.sh
# 产物：build/DYAuthorName.dylib（arm64 + arm64e，未签名）
```

没有 Mac 的话，把这个工程放到 GitHub 仓库里，用仓库自带的
GitHub Actions（`.github/workflows/build.yml`）编译，产物在 Artifacts 里下载。

## 注入

自签注入时，把 `DYins.dylib` 和 `DYAuthorName.dylib` **两个一起注入**抖音 IPA，
再签名安装。顺序一般不敏感；如果自签工具可以选加载顺序，让 DYAuthorName 在后。

## 测试与排障

1. 打开抖音，用 DYins 的“无水印保存”或“解析保存”保存一个视频；
2. 到相册打开该视频，上滑查看信息，日期下方应显示
   `抖音号: … · 抖音用户: … · 发布时间: …`；
3. 如果没显示，连接电脑看系统日志，搜索 `[DYAuthorName]`：
   - `Hook 已安装`：插件加载成功；
   - `捕获到作品信息` / `从页面模型 … 取得作者信息`：作者信息抓到了；
   - `设置相册原始文件名`：文件名已设置；
   - `保存视频时未取得作者信息`：保存路径走通了，但作者信息没抓到，
     需要根据抖音 41.5.0 的模型结构再适配，把日志发回来继续改。

## 已知限制

- 这是第一版，未在 iOS 27.0.1 + 抖音 41.5.0 真机上验证过；
  作者信息抓取依赖抖音内部模型字段名，版本变化后可能需要适配。
- 只处理通过 `PHAssetCreationRequest` 保存的视频（DYins 走的是这条路）。
- 批量保存多个不同作者的视频时，作者信息以保存瞬间当前作品为准，
  可能出现对不上的情况，第一版建议单个保存测试。
