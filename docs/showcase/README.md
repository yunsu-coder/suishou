# 黄昏来信 · A Letter at Dusk

[返回随手](../../README.md) · [English overview](../../README.en.md) · [灵感板操作指南](../../plugins-market/view-inspiration/README.md)

一组素材可以生成两份不同的成果。下面的拼图和 Markdown 都来自随手的灵感板，使用项目自带的欢迎插画和应用图标。

*One board, two outputs. MarkNote exported the collage and the Markdown below from the same two image cards and a text card.*

| 星夜版拼图 · Collage | 卡片顺序 · Board order |
| --- | --- |
| <img src="board-export.jpg" width="360" alt="黄昏来信，窗边的暖灯、暮色和印章"> | **01　图片**<br>暮色 · 傍晚的光<br><br>**02　文字卡**<br>场景笔记<br><br>**03　图片**<br>标记 · 一枚印章 |

## 在自己的工作台试试

1. 新建一块灵感板，添加两张图片，分别写下短注。
2. 右键第一张图片，选择「在下方插入文字卡」，填入 `## 场景笔记`。
3. 点「拼图」，选择「星夜」「完整保留」，勾选「附上卡片短注」。副标题为“窗边一盏灯，等一封迟来的信。”
4. 返回灵感板，点「生成笔记」。图片沿用工作台里的文件，文字卡成为独立段落。

## 生成的 Markdown

```markdown
# 黄昏来信

暮色中的场景与配色

## 1. 暮色

![暮色](img/暮色.jpg)

傍晚的光

## 场景笔记

## 2. 标记

![标记](img/标记.png)

一枚印章
```

这里的 `img/` 指向随手工作台里的 `source/image/`。如需交给其他 Markdown 工具使用，选择「导出原件」，将生成的 `index.md` 和 `assets/` 放在一起。

The `img/` paths refer to the workspace image library. Choose **Export Originals** to create a portable folder with `index.md` and `assets/`.
