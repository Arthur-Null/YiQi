#!/usr/bin/env python3
# 在同文输入法源码上接入一炁：雾凇词库、输入方式切换按钮（C2）、剪贴板同步（C3、C4、C5）。
import pathlib
import sys

T = pathlib.Path(sys.argv[1])
VERSION = sys.argv[2]


def patch(rel, old, new, count=1):
    p = T / rel
    s = p.read_text()
    if s.count(old) != count:
        sys.exit(f"patch failed: {rel}: {old[:60]!r}")
    p.write_text(s.replace(old, new))


patch("app/build.gradle.kts", '    id("com.osfans.trime.opencc-data")\n', "")
patch("app/build.gradle.kts", 'applicationId = "com.osfans.trime"', 'applicationId = "im.yiqi.input"')
patch("app/build.gradle.kts", "minSdk = 21", "minSdk = 24")
major, minor, micro = (int(x) for x in VERSION.split("-")[0].split("."))
patch("app/build.gradle.kts", "versionCode = 20261101", f"versionCode = {20261101 + major * 10000 + minor * 100 + micro}")
patch("app/build.gradle.kts", 'versionName = "3.3.13"', f'versionName = "{VERSION}"')
patch("app/build.gradle.kts", 'resValue("string", "trime_app_name", "@string/app_name_release")',
      'resValue("string", "trime_app_name", "一炁输入法")')
patch("app/build.gradle.kts", "    implementation(libs.kotlinx.coroutines)\n",
      "    implementation(libs.kotlinx.coroutines)\n"
      '    implementation("com.squareup.okhttp3:okhttp:4.12.0")\n'
      )

# C2: 首次打开只需两步（启用、选用），数据放在应用内部；默认只列出小鹤双拼与全拼
patch("app/src/main/java/com/osfans/trime/data/prefs/AppPrefs.kt",
      "DATA_STORAGE_MODE, DataStorageMode.EXTERNAL_SYNC)", "DATA_STORAGE_MODE, DataStorageMode.APP_STORAGE)")
patch("app/src/main/java/com/osfans/trime/core/data/UserDataManager.kt",
      "          - schema: luna_pinyin\n          - schema: luna_pinyin_simp\n",
      "          - schema: rime_frost_double_pinyin_flypy\n          - schema: rime_frost\n")
# 旧版（雾凇词库）在手机上留下的 default.custom.yaml 仍列着已不存在的方案，会让部署失败、拼音打不出来：发现旧内容就重写
patch("app/src/main/java/com/osfans/trime/core/data/UserDataManager.kt",
      "        if (!custom.exists() && custom.createNewFile()) {\n            custom.writeText(",
      "        if (custom.exists() && !custom.readText().contains(\"rime_frost\")) custom.delete()\n"
      "        if (!custom.exists() && custom.createNewFile()) {\n            custom.writeText(")
patch("app/src/main/java/com/osfans/trime/ui/setup/SetupActivity.kt",
      "        viewPager.isUserInputEnabled = modeSetupDone\n\n        prevButton.isGone = isFirstPage\n",
      "        viewPager.isUserInputEnabled = false\n\n        prevButton.isGone = viewPager.currentItem <= 1\n")
patch("app/src/main/java/com/osfans/trime/ui/setup/SetupPage.kt",
      "            Enable -> R.string.setup__step_two\n            Select -> R.string.setup__step_three\n",
      "            Enable -> R.string.setup__step_one\n            Select -> R.string.setup__step_two\n")

# C3, C5: 剪贴板同步接入
patch("app/src/main/java/com/osfans/trime/TrimeApplication.kt",
      "            ClipboardHelper.init(ctx)\n",
      "            ClipboardHelper.init(ctx)\n"
      "            com.osfans.trime.qi.QiSync.onRemoteClip = { ClipboardHelper.onRemoteClip(it) }\n"
      "            com.osfans.trime.qi.QiSync.init(ctx)\n")
# 远端写入系统剪贴板后紧接着的 onPrimaryClipChanged 是回声：不回传给 QiSync，也不重复入库
patch("app/src/main/java/com/osfans/trime/data/db/ClipboardHelper.kt",
      "                if (bean.text.isNullOrBlank()) return@withLock\n",
      "                if (bean.text.isNullOrBlank()) return@withLock\n"
      "                if (bean.text == qiRemoteEcho) {\n"
      "                    qiRemoteEcho = null\n"
      "                    return@withLock\n"
      "                }\n"
      "                com.osfans.trime.qi.QiSync.onLocalCopy(bean.text)\n")
# C3: 远端剪贴板到达：写系统剪贴板供常规粘贴，同时直接写入剪贴板历史并刷新候选栏气泡。
# Android 10+ 键盘不在前台时读不到 primaryClip，不能指望 onPrimaryClipChanged 入库。
patch("app/src/main/java/com/osfans/trime/data/db/ClipboardHelper.kt",
      "    private suspend fun removeOutdated() {\n",
      "    @Volatile\n"
      "    private var qiRemoteEcho: String? = null\n\n"
      "    fun onRemoteClip(text: String) {\n"
      "        if (text.isBlank()) return\n"
      "        qiRemoteEcho = text\n"
      "        launch(Dispatchers.Main) {\n"
      "            try {\n"
      "                clipboardManager.setPrimaryClip(android.content.ClipData.newPlainText(\"Qi\", text))\n"
      "            } catch (exception: Exception) {\n"
      "                Timber.w(\"Failed to set primary clip: $exception\")\n"
      "            }\n"
      "        }\n"
      "        launch {\n"
      "            mutex.withLock {\n"
      "                val bean = DatabaseBean(text = text)\n"
      "                if (text.matchesAny(outputRules) || text.removeRegexSet(compareRules).isEmpty()) {\n"
      "                    updateLastBean(bean)\n"
      "                    return@withLock\n"
      "                }\n"
      "                try {\n"
      "                    clbDao.find(text)?.let {\n"
      "                        updateLastBean(it.copy(time = bean.time))\n"
      "                        clbDao.updateTime(it.id, bean.time)\n"
      "                        return@withLock\n"
      "                    }\n"
      "                    val insertedBean =\n"
      "                        clbDb.withTransaction {\n"
      "                            val rowId = clbDao.insert(bean)\n"
      "                            removeOutdated()\n"
      "                            clbDao.get(rowId) ?: bean\n"
      "                        }\n"
      "                    updateLastBean(insertedBean)\n"
      "                    updateItemCount()\n"
      "                } catch (exception: Exception) {\n"
      "                    Timber.w(\"Failed to store remote clip: $exception\")\n"
      "                    updateLastBean(bean)\n"
      "                }\n"
      "            }\n"
      "        }\n"
      "    }\n\n"
      "    private suspend fun removeOutdated() {\n")
# C3: 手机端候选栏显示同步来的内容：键盘刚出现时也显示近期内容，并留足从电脑转到手机的时间
patch("app/src/main/java/com/osfans/trime/ime/bar/InputBarDelegate.kt",
      "    private var isClipboardFresh: Boolean = false\n",
      "    private var isClipboardFresh: Boolean = false\n"
      "    private var qiShownClipTime = 0L\n")
patch("app/src/main/java/com/osfans/trime/ime/bar/InputBarDelegate.kt",
      "                alwaysUi.clipboardUi.text.text = it.text.take(42)\n",
      "                alwaysUi.clipboardUi.text.text = it.text.take(42)\n"
      "                qiShownClipTime = it.time\n")
patch("app/src/main/java/com/osfans/trime/ime/bar/InputBarDelegate.kt",
      "            ClipboardHelper.addOnUpdateListener(onClipboardUpdateListener)\n",
      "            ClipboardHelper.addOnUpdateListener(onClipboardUpdateListener)\n"
      "            ClipboardHelper.lastBean?.let {\n"
      "                if (System.currentTimeMillis() - it.time < clipboardSuggestionTimeout * 1000L) {\n"
      "                    onClipboardUpdateListener.onUpdate(it)\n"
      "                }\n"
      "            }\n")
patch("app/src/main/java/com/osfans/trime/ime/bar/InputBarDelegate.kt",
      "    override fun onStartInput(info: EditorInfo) {\n",
      "    override fun onStartInput(info: EditorInfo) {\n"
      "        com.osfans.trime.qi.QiSync.onKeyboardShow()\n"
      # 键盘获得焦点时可读 primaryClip：补读后台期间本机复制的文本并立即推送（时间戳去重，无新复制即 no-op）
      "        if (prefs.clipboard.clipboardListening.getValue()) ClipboardHelper.onPrimaryClipChanged()\n"
      # 后台期间收到的远端剪贴板：键盘弹起即出气泡（已显示过 / 已点掉的不重复弹）
      "        ClipboardHelper.lastBean?.let {\n"
      "            if (it.time != qiShownClipTime &&\n"
      "                System.currentTimeMillis() - it.time < clipboardSuggestionTimeout * 1000L\n"
      "            ) {\n"
      "                onClipboardUpdateListener.onUpdate(it)\n"
      "            }\n"
      "        }\n"
      "        val want = com.osfans.trime.qi.QiSyncActivity.currentScheme()\n"
      "        rime.launchOnReady { api ->\n"
      "            if (api.statusCached.schemaId != want) api.selectSchema(want)\n"
      "        }\n")
# C2: 输入方式切换后立即更新工具栏图标与空格键方案显示，无需等待输入第一个字符
patch("app/src/main/java/com/osfans/trime/ime/bar/InputBarDelegate.kt",
      "    override fun onRimeOptionUpdated(value: RimeMessage.OptionMessage.Data) {\n",
      "    override fun onRimeSchemaUpdated(schema: com.osfans.trime.core.SchemaItem) {\n"
      "        alwaysUi.updateButtonsStyle(\"qi_flypy\", schema.id == com.osfans.trime.qi.QiSyncActivity.FLYPY)\n"
      "        syncToolbarOptionStates()\n"
      "    }\n\n"
      "    override fun onRimeOptionUpdated(value: RimeMessage.OptionMessage.Data) {\n")
patch("app/src/main/java/com/osfans/trime/ime/keyboard/CommonKeyboardActionListener.kt",
      "            private fun handleSwitchCharset(action: KeyAction) {\n"
      "                val option = action.toggle.ifEmpty { return }\n",
      "            private fun handleSwitchCharset(action: KeyAction) {\n"
      "                val option = action.toggle.ifEmpty { return }\n"
      "                if (option == \"qi_flypy\") {\n"
      "                    rime.launchOnReady { api ->\n"
      "                        val target = if (api.statusCached.schemaId == com.osfans.trime.qi.QiSyncActivity.FLYPY) {\n"
      "                            com.osfans.trime.qi.QiSyncActivity.QUANPIN\n"
      "                        } else {\n"
      "                            com.osfans.trime.qi.QiSyncActivity.FLYPY\n"
      "                        }\n"
      "                        val raw = if (api.statusCached.isComposing) api.getRawInput() else \"\"\n"
      "                        com.osfans.trime.qi.QiSyncActivity.requestScheme(target)\n"
      "                        api.selectSchema(target)\n"
      "                        if (raw.isNotEmpty()) api.simulateKeySequence(raw)\n"
      "                    }\n"
      "                    return\n"
      "                }\n")
patch("app/src/main/java/com/osfans/trime/ime/keyboard/KeyboardWindow.kt",
      "    override fun onRimeSchemaUpdated(schema: SchemaItem) {\n"
      "        switchKeyboard(\".default\")\n"
      "    }\n",
      "    override fun onRimeSchemaUpdated(schema: SchemaItem) {\n"
      "        switchKeyboard(\".default\")\n"
      "        ContextCompat.getMainExecutor(service).execute {\n"
      "            cachedKeyboards.values.forEach { (_, v) -> v.invalidateAllKeys() }\n"
      "        }\n"
      "    }\n")
# C2: 工具栏按钮支持 badge@ 圆角线框徽标，并统一图标按钮内边距（含候选栏展开箭头）
patch("app/src/main/java/com/osfans/trime/ime/bar/ui/ToolButton.kt",
      "        image.padding = dp(4)\n",
      "        image.padding = dp(9)\n")
patch("app/src/main/java/com/osfans/trime/ime/bar/ui/ToolButton.kt",
      "        } else if (style.startsWith(\"ic@\")) {\n",
      "        } else if (style.startsWith(\"badge@\")) {\n"
      "            com.osfans.trime.qi.QiBadgeDrawable(context, style.substring(6))\n"
      "        } else if (style.startsWith(\"ic@\")) {\n")
# C3: 候选栏剪贴板提示改为微信输入法风格圆角气泡卡片
patch("app/src/main/java/com/osfans/trime/ime/bar/ui/ClipboardSuggestionUi.kt",
      "            val spacing = dp(4)\n",
      "            val spacing = dp(8)\n"
      "            setPadding(dp(4), 0, dp(4), 0)\n")
patch("app/src/main/java/com/osfans/trime/ime/bar/ui/ClipboardSuggestionUi.kt",
      "            imageDrawable =\n"
      "                drawable(R.drawable.ic_clipboard_24)!!.apply {\n"
      "                    setTint(scope.colors.candidateTextColor)\n"
      "                }\n",
      "            imageDrawable =\n"
      "                drawable(R.drawable.ic_clipboard_24)!!.apply {\n"
      "                    setTint(scope.color(\"accent_back\"))\n"
      "                }\n")
patch("app/src/main/java/com/osfans/trime/ime/bar/ui/ClipboardSuggestionUi.kt",
      "        background = rippleDrawable(scope.colors.hilitedCandidateBackColor)\n",
      "        background = android.graphics.drawable.GradientDrawable().apply {\n"
      "            setColor(scope.color(\"text_back_color\"))\n"
      "            cornerRadius = ctx.dp(16).toFloat()\n"
      "        }\n")
patch("app/src/main/java/com/osfans/trime/ime/bar/ui/ClipboardSuggestionUi.kt",
      "        icon.imageDrawable?.setTint(scope.colors.candidateTextColor)\n"
      "        text.setTextColor(scope.colors.candidateTextColor)\n"
      "        dismiss.imageDrawable?.setTint(scope.colors.candidateTextColor)\n"
      "        suggestionView.background =\n"
      "            rippleDrawable(scope.colors.hilitedCandidateBackColor)\n",
      "        icon.imageDrawable?.setTint(scope.color(\"accent_back\"))\n"
      "        text.setTextColor(scope.colors.candidateTextColor)\n"
      "        dismiss.imageDrawable?.setTint(scope.color(\"comment_text_color\"))\n"
      "        suggestionView.background = android.graphics.drawable.GradientDrawable().apply {\n"
      "            setColor(scope.color(\"text_back_color\"))\n"
      "            cornerRadius = ctx.dp(16).toFloat()\n"
      "        }\n")
# C6: 浅色/深色按键增加底部立体阴影，贴近微信输入法与原生键盘质感
# F26：底影与细轮廓取主题配色 qi_key_shadow_color / qi_key_outline_color（浅色 0x33000000 底影 + 0x14000000 描边，
# 深色保持 0x22000000 底影、描边透明），底影下移 1.2dp；描边约 0.5dp（至少 1px），压在键帽边缘内侧，按下态同样描边
patch("app/src/main/java/com/osfans/trime/ime/keyboard/KeyView.kt",
      "        bg.setBounds(\n"
      "            paddingLeft,\n"
      "            paddingTop,\n"
      "            width - paddingRight,\n"
      "            height - paddingBottom,\n"
      "        )\n"
      "        bg.draw(canvas)\n",
      "        if (!keyPressed) {\n"
      "            val sh = GradientDrawable().apply {\n"
      "                setColor(qiChromeColor(\"qi_key_shadow_color\", 0x22000000))\n"
      "                k.roundCorner.takeIf { it > 0f }?.let { cornerRadius = dp(it) }\n"
      "            }\n"
      "            val dy = (dp(1.2f) + 0.5f).toInt()\n"
      "            sh.setBounds(paddingLeft, paddingTop + dy, width - paddingRight, height - paddingBottom + dy)\n"
      "            sh.draw(canvas)\n"
      "        }\n"
      "        bg.setBounds(\n"
      "            paddingLeft,\n"
      "            paddingTop,\n"
      "            width - paddingRight,\n"
      "            height - paddingBottom,\n"
      "        )\n"
      "        bg.draw(canvas)\n"
      "        val qiOutline = qiChromeColor(\"qi_key_outline_color\", 0)\n"
      "        if (qiOutline ushr 24 != 0) {\n"
      "            val ol = GradientDrawable().apply {\n"
      "                setColor(0)\n"
      "                setStroke(maxOf(1, (dp(0.5f) + 0.5f).toInt()), qiOutline)\n"
      "                k.roundCorner.takeIf { it > 0f }?.let { cornerRadius = dp(it) }\n"
      "            }\n"
      "            ol.setBounds(paddingLeft, paddingTop, width - paddingRight, height - paddingBottom)\n"
      "            ol.draw(canvas)\n"
      "        }\n")
patch("app/src/main/java/com/osfans/trime/ime/keyboard/KeyView.kt",
      "    private fun drawBackground(canvas: Canvas, k: Key) {\n",
      "    private fun qiChromeColor(key: String, fallback: Int): Int =\n"
      "        runCatching { com.osfans.trime.data.theme.ColorManager.getColor(key) }.getOrDefault(fallback)\n"
      "\n"
      "    private fun drawBackground(canvas: Canvas, k: Key) {\n")
# C6: 修复按键字符不居中：无上方长按提示的按键不做垂直下移，全角标点与符号按字形墨迹边界精确居中
# F20：下划线「_」不做墨迹居中，走字体基线，与居中的短横「-」高度区分（同 iOS KeyCell.opticalText）
patch("app/src/main/java/com/osfans/trime/ime/keyboard/KeyView.kt",
      "        if (label.isIconFont) {\n"
      "            drawIcon(canvas, label, textSize.toInt(), textColor, key.keyTextOffsetX, key.keyTextOffsetY)\n"
      "        } else {\n"
      "            textPaint.apply {\n"
      "                color = textColor\n"
      "                this.textSize = textSize\n"
      "                typeface = theme.fonts.key\n"
      "                clearShadowLayer()\n"
      "            }\n\n"
      "            val centerX = (width - paddingLeft - paddingRight) / 2f + paddingLeft\n"
      "            val centerY = (height - paddingTop - paddingBottom) / 2f + paddingTop\n"
      "            val fontMetrics = textPaint.fontMetrics\n"
      "            val adjustmentY = -(fontMetrics.ascent + fontMetrics.descent) / 2f\n\n"
      "            canvas.drawText(label, centerX + sp(key.keyTextOffsetX), centerY + adjustmentY + sp(key.keyTextOffsetY), textPaint)\n"
      "        }\n",
      "        val hasTopSymbol = key.symbolLabel.isNotEmpty() && !keyboardView.hideKeySymbol\n"
      "        val offsetY = if (hasTopSymbol) key.keyTextOffsetY else 0f\n"
      "        if (label.isIconFont) {\n"
      "            drawIcon(canvas, label, textSize.toInt(), textColor, key.keyTextOffsetX, offsetY)\n"
      "        } else {\n"
      "            textPaint.apply {\n"
      "                color = textColor\n"
      "                this.textSize = textSize\n"
      "                typeface = theme.fonts.key\n"
      "                clearShadowLayer()\n"
      "            }\n\n"
      "            val centerX = (width - paddingLeft - paddingRight) / 2f + paddingLeft\n"
      "            val centerY = (height - paddingTop - paddingBottom) / 2f + paddingTop\n"
      "            // F20：符号页「中/英」当前符号语言实色、另一半淡色（Qi_sym_en 在中文符号页，Qi_sym_zh 在英文符号页）\n"
      "            val qiSymLang = if (label == \"中/英\") {\n"
      "                when (key.click?.select) { \"symbols_en\" -> 0; \"symbols\" -> 2; else -> -1 }\n"
      "            } else {\n"
      "                -1\n"
      "            }\n"
      "            if (qiSymLang >= 0) {\n"
      "                val parts = arrayOf(\"中\", \"/\", \"英\")\n"
      "                val fm = textPaint.fontMetrics\n"
      "                val baseY = centerY - (fm.ascent + fm.descent) / 2f + sp(offsetY)\n"
      "                textPaint.textAlign = Paint.Align.LEFT\n"
      "                var x = centerX - parts.sumOf { textPaint.measureText(it).toDouble() }.toFloat() / 2f + sp(key.keyTextOffsetX)\n"
      "                parts.forEachIndexed { i, part ->\n"
      "                    textPaint.color = if (i == qiSymLang) textColor else (textColor and 0x00FFFFFF) or 0x66000000\n"
      "                    canvas.drawText(part, x, baseY, textPaint)\n"
      "                    x += textPaint.measureText(part)\n"
      "                }\n"
      "                textPaint.color = textColor\n"
      "                textPaint.textAlign = Paint.Align.CENTER\n"
      "            } else if (label.length == 1 && !label[0].isLetterOrDigit() && label != \"_\") {\n"
      "                // 下划线保留字体基线（贴近键帽下部），不做墨迹居中，才能和居中的「-」一眼区分\n"
      "                val ink = Rect()\n"
      "                textPaint.textAlign = Paint.Align.LEFT\n"
      "                textPaint.getTextBounds(label, 0, label.length, ink)\n"
      "                canvas.drawText(\n"
      "                    label,\n"
      "                    centerX - ink.exactCenterX() + sp(key.keyTextOffsetX),\n"
      "                    centerY - ink.exactCenterY() + sp(offsetY),\n"
      "                    textPaint,\n"
      "                )\n"
      "                textPaint.textAlign = Paint.Align.CENTER\n"
      "            } else {\n"
      "                val fontMetrics = textPaint.fontMetrics\n"
      "                val adjustmentY = -(fontMetrics.ascent + fontMetrics.descent) / 2f\n"
      "                canvas.drawText(label, centerX + sp(key.keyTextOffsetX), centerY + adjustmentY + sp(offsetY), textPaint)\n"
      "            }\n"
      "        }\n")
patch("app/src/main/java/com/osfans/trime/ime/keyboard/KeyView.kt",
      "            for (i in lines.indices) {\n"
      "                val lineY = startY + lineHeight * i\n"
      "                canvas.drawText(lines[i], centerX, lineY, symbolPaint)\n"
      "            }\n",
      "            for (i in lines.indices) {\n"
      "                val line = lines[i]\n"
      "                val lineY = startY + lineHeight * i\n"
      "                if (line.length == 1 && !line[0].isLetterOrDigit()) {\n"
      "                    val ink = Rect()\n"
      "                    symbolPaint.textAlign = Paint.Align.LEFT\n"
      "                    symbolPaint.getTextBounds(line, 0, line.length, ink)\n"
      "                    canvas.drawText(line, centerX - ink.exactCenterX(), lineY, symbolPaint)\n"
      "                    symbolPaint.textAlign = Paint.Align.CENTER\n"
      "                } else {\n"
      "                    canvas.drawText(line, centerX, lineY, symbolPaint)\n"
      "                }\n"
      "            }\n")
patch("app/src/main/java/com/osfans/trime/data/prefs/AppPrefs.kt",
      "            CLIPBOARD_SUGGESTION_TIMEOUT,\n            20,\n",
      "            CLIPBOARD_SUGGESTION_TIMEOUT,\n            100,\n")
# C1: 减少安卓端误触：提高长按触发阈值避免打字误出长按符号，并扩展边缘空白处热区
patch("app/src/main/java/com/osfans/trime/data/prefs/AppPrefs.kt",
      "        val expandKeypressArea = switch(R.string.expand_keypress_area_to_edge, EXPAND_KEYPRESS_AREA, false)\n",
      "        val expandKeypressArea = switch(R.string.expand_keypress_area_to_edge, EXPAND_KEYPRESS_AREA, true)\n")
patch("app/src/main/java/com/osfans/trime/data/prefs/AppPrefs.kt",
      "            LONG_PRESS_TIMEOUT,\n            300,\n",
      "            LONG_PRESS_TIMEOUT,\n            420,\n")

# C4: 经公网服务器中转需要联网（切网后立即重连需监听网络状态）；在线更新需要安装新版的权限
patch("app/src/main/AndroidManifest.xml",
      "    <application\n",
      '    <uses-permission android:name="android.permission.INTERNET" />\n'
      '    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />\n'
      '    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />\n\n    <application\n')

# C2, C3: 设置入口
patch("app/src/main/AndroidManifest.xml",
      '        <activity\n            android:name=".ui.setup.SetupActivity"',
      '        <activity\n            android:name=".qi.QiSyncActivity"\n            android:launchMode="singleTop"\n            android:exported="false" />\n\n'
      '        <activity\n            android:name=".ui.setup.SetupActivity"')
patch("app/src/main/java/com/osfans/trime/ui/main/MainFragment.kt",
      "        preferenceScreen = preferenceManager.createPreferenceScreen(requireContext()).apply {\n",
      "        preferenceScreen = preferenceManager.createPreferenceScreen(requireContext()).apply {\n"
      '            addPreference(\n'
      '                title = "输入方式与剪贴板同步",\n'
      '                summary = "小鹤双拼 / 全拼切换；剪贴板同步；检查更新",\n'
      '                icon = R.drawable.ic_clipboard_24,\n'
      '            ) {\n'
      '                startActivity(android.content.Intent(requireContext(), com.osfans.trime.qi.QiSyncActivity::class.java))\n'
      '            }\n')

# 隔空传送（docs/SPEC_UX.md §4）：用户发起的上传 / 接收由 dataSync 前台服务承载，传完即停
patch("app/src/main/AndroidManifest.xml",
      '    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />\n',
      '    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />\n'
      '    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />\n'
      '    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_DATA_SYNC" />\n')
patch("app/src/main/AndroidManifest.xml",
      '        <activity\n            android:name=".qi.QiSyncActivity"\n            android:launchMode="singleTop"\n            android:exported="false" />\n\n',
      '        <activity\n            android:name=".qi.QiSyncActivity"\n            android:launchMode="singleTop"\n            android:exported="false" />\n\n'
      '        <activity\n            android:name=".qi.QiAirdropActivity"\n            android:launchMode="singleTop"\n            android:exported="false" />\n\n'
      '        <service\n            android:name=".qi.QiAirdropService"\n            android:exported="false"\n'
      '            android:foregroundServiceType="dataSync" />\n\n')

# C2: 设置首页只保留普通用户需要的条目，去掉 Rime / 同文底层技术项（含顶部部署与开发者菜单）
for indent, route, title, icon in [
    ("            ", "SchemaList", "schemata", "ic_round_view_list_24"),
    ("            ", "UserDict", "user_dictionary", "ic_baseline_book_24"),
    ("            ", "Profile", "profile", "ic_baseline_snippet_folder_24"),
    ("                ", "General", "general", "ic_baseline_tune_24"),
    ("                ", "CandidatesWindow", "candidates_window", "ic_baseline_list_alt_24"),
    ("                ", "Theme", "theme", "ic_baseline_color_lens_24"),
    ("                ", "Advanced", "advanced", "ic_baseline_more_horiz_24"),
]:
    patch("app/src/main/java/com/osfans/trime/ui/main/MainFragment.kt",
          f"{indent}addDestinationPreference(\n{indent}    R.string.{title},\n{indent}    R.drawable.{icon},\n"
          f"{indent}    NavigationRoute.{route},\n{indent})\n", "")
patch("app/src/main/java/com/osfans/trime/ui/main/MainActivity.kt",
      "        val optionMenuItems = listOf(\n"
      "            menu.item(R.string.deploy, R.drawable.ic_baseline_refresh_reversed_24, showAsAction = true) {\n"
      "                viewModel.rime.launchOnReady { it.deploy() }\n"
      "            },\n"
      "            menu.item(R.string.test_input, R.drawable.ic_baseline_keyboard_24, showAsAction = true) {\n"
      "                testInputPanel?.show(window)\n"
      "            },\n"
      "            menu.item(R.string.developer) {\n"
      "                navController.navigate(NavigationRoute.Developer)\n"
      "            },\n"
      "            menu.item(R.string.about) {\n"
      "                navController.navigate(NavigationRoute.About)\n"
      "            },\n"
      "        )\n",
      "        val optionMenuItems = listOf(\n"
      "            menu.item(R.string.test_input, R.drawable.ic_baseline_keyboard_24, showAsAction = true) {\n"
      "                testInputPanel?.show(window)\n"
      "            },\n"
      "        )\n")

# C2, C6: 完成首次两步引导后，桌面图标与键盘齿轮都直接打开一炁设置页，不再经过同文的设置列表；
# 只有一炁设置页里的「更多键盘设置」会进入同文的子页面，返回时直接回到一炁设置页
MA = "app/src/main/java/com/osfans/trime/ui/main/MainActivity.kt"
patch(MA,
      "        if (SetupActivity.shouldShowUp()) {\n            startActivity<SetupActivity>()\n            finish()\n            return\n        }\n",
      "        if (SetupActivity.shouldShowUp()) {\n            startActivity<SetupActivity>()\n            finish()\n            return\n        }\n"
      "        if (intent?.action != Intent.ACTION_RUN) {\n"
      "            startActivity(\n"
      "                Intent(this, com.osfans.trime.qi.QiSyncActivity::class.java)\n"
      "                    .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),\n"
      "            )\n"
      "            finish()\n"
      "            return\n"
      "        }\n")
patch(MA, "    private lateinit var navController: NavController\n",
      "    private lateinit var navController: NavController\n    private var qiSubPage = false\n")
patch(MA, "            dest.label?.let { viewModel.setToolbarTitle(it.toString()) }\n",
      "            if (qiSubPage && dest.hasRoute<NavigationRoute.Main>()) {\n"
      "                finish()\n"
      "                return@addOnDestinationChangedListener\n"
      "            }\n"
      "            dest.label?.let { viewModel.setToolbarTitle(it.toString()) }\n")
patch(MA, "                navController.navigate(route)\n",
      "                navController.navigate(route)\n                qiSubPage = true\n")
patch(MA,
      "            Intent.ACTION_MAIN -> if (SetupActivity.shouldShowUp()) {\n                startActivity<SetupActivity>()\n            }\n",
      "            Intent.ACTION_MAIN -> {\n"
      "                if (SetupActivity.shouldShowUp()) {\n"
      "                    startActivity<SetupActivity>()\n"
      "                } else {\n"
      "                    startActivity(\n"
      "                        Intent(this, com.osfans.trime.qi.QiSyncActivity::class.java)\n"
      "                            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),\n"
      "                    )\n"
      "                }\n"
      "                finish()\n"
      "            }\n")

KB = "app/src/main/java/com/osfans/trime/ime/keyboard/"
patch(KB + "Keyboard.kt", "    fun resetShift() {\n",
      "    private var lastShiftTap = 0L\n\n"
      "    fun clickShift() {\n"
      "        val now = android.os.SystemClock.elapsedRealtime()\n"
      "        val key = mShiftKey\n"
      "        val shifted = modifier.hasFlag(KeyEvent.META_SHIFT_ON)\n"
      "        when {\n"
      "            key?.isOn == true -> {\n"
      "                key.setOn(false)\n"
      "                setModifier(KeyEvent.META_SHIFT_ON, false)\n"
      "            }\n"
      "            shifted && now - lastShiftTap < 400 -> key?.setOn(true)\n"
      "            shifted -> setModifier(KeyEvent.META_SHIFT_ON, false)\n"
      "            else -> setModifier(KeyEvent.META_SHIFT_ON, true)\n"
      "        }\n"
      "        lastShiftTap = now\n"
      "    }\n\n"
      "    fun resetShift() {\n")
patch(KB + "KeyView.kt",
      "        if (action.isModifierKey) {\n            keyboard.clickModifierKey(\n",
      "        if (action.isModifierKey && key.isShift) {\n"
      "            keyboard.clickShift()\n"
      "            keyboardView.invalidateAllKeys()\n"
      "            return\n"
      "        }\n\n"
      "        if (action.isModifierKey) {\n            keyboard.clickModifierKey(\n")
patch(KB + "Key.kt", "    fun getLabel(): String = when {\n",
      "    fun getLabel(): String = when {\n"
      '        isShift -> when {\n'
      '            isOn -> "ic@qi_shift_lock"\n'
      '            parent.modifier.hasFlag(KeyEvent.META_SHIFT_ON) -> "ic@qi_shift_on"\n'
      '            else -> "ic@qi_shift"\n'
      '        }\n\n')
patch(KB + "KeyView.kt",
      "        val halfSize = size / 2\n\n        val cmdName = iconName.toIconName()\n",
      "        val halfSize = size / 2\n\n"
      "        val qiName = iconName.removePrefix(\"ic@\")\n"
      "        if (com.osfans.trime.qi.QiIcons.has(qiName)) {\n"
      "            val qx = (width - paddingLeft - paddingRight) / 2f + paddingLeft + sp(offsetX)\n"
      "            val qy = when (isTop) {\n"
      "                true -> paddingTop + halfSize + sp(offsetY)\n"
      "                false -> height - paddingBottom - size + sp(offsetY)\n"
      "                null -> (height - paddingTop - paddingBottom) / 2f + paddingTop + sp(offsetY)\n"
      "            }\n"
      "            com.osfans.trime.qi.QiIcons.draw(canvas, qiName, qx, qy, size * 0.95f, color)\n"
      "            return\n"
      "        }\n\n"
      "        val cmdName = iconName.toIconName()\n")
patch(KB + "KeyView.kt",
      "        isSlideCursor = key.click?.isSlideCursor ?: false\n",
      "        isSlideCursor = key.click?.let {\n"
      "            it.isSlideCursor || (!it.isModifierKey && !it.isRepeatable && !it.isSlideDelete)\n"
      "        } ?: false\n")

# C2: 一炁主题：简洁的键盘外观（浅色 / 深色跟随系统），左上角「小鹤 / 全拼」按钮
ROOT = pathlib.Path(__file__).resolve().parent
base = (T / "app/src/main/assets/shared/trime.yaml").read_text()


def section(name, until):
    a = base.index(f"\n{name}:\n") + 1
    b = base.index(f"\n{until}:\n", a) + 1
    return base[a:b]


keys = section("preset_keys", "preset_keyboards").replace("preset_keys:\n", """preset_keys:
  Qi_scheme: {toggle: qi_flypy, send: SWITCH_CHARSET, states: [ 全拼, 小鹤 ]}
  Qi_lang: {toggle: ascii_mode, send: SWITCH_CHARSET, states: [ 中, 英 ]}
  Qi_symbols: {label: 符号, send: Eisu_toggle, select: .qi_symbols}
  Qi_sym_en: {label: 中/英, send: Eisu_toggle, select: symbols_en}
  Qi_sym_zh: {label: 中/英, send: Eisu_toggle, select: symbols}
  Qi_newline: {label: 换行, commit: "\\n", select: .default}
  Qi_digits: {label: '123', send: Eisu_toggle, select: digits}
  Qi_number: {label: 'ic@qi_pad', send: Eisu_toggle, select: number}
  Qi_back: {label: 'ic@qi_back', send: Eisu_toggle, select: .default}
  Qi_shift: {label: 'ic@qi_shift', send: Shift_L}
  Qi_backspace: {label: 'ic@qi_backspace', repeatable: true, send: BackSpace}
  Qi_space: {label: 空格, functional: false, send: space}
  Qi_emoji: {label: 'ic@qi_emoji', send: FUNCTION, command: liquid_keyboard, option: "表情"}
  Qi_lq_exit: {label: 'ic@qi_back', send: FUNCTION, command: liquid_keyboard, option: "-1"}
""", 1)
liquid = section("liquid_keyboard", "android_keys")
liquid = (ROOT / "theme/yiqi.liquid.yaml").read_text() + liquid[liquid.index("\n  tabs:\n") + 1:]
liquid = liquid.replace("  emoji:\n    type: SINGLE\n", "  emoji:\n    type: SINGLE\n    name: 表情\n", 1)
liquid = liquid.replace("    name: 全emoji\n", "    name: 全部表情\n", 1)
theme = ((ROOT / "theme/yiqi.head.yaml").read_text() + "\n"
         + liquid + section("android_keys", "preset_keys") + keys + "\n"
         + (ROOT / "theme/yiqi.tail.yaml").read_text())
(T / "app/src/main/assets/shared/yiqi.trime.yaml").write_text(theme)
# C2: 表情面板：格子无底色，列数按屏幕宽度均分，右侧不留白
# C6: 表情等面板底栏（fixed_key_bar）也用 QiIcons 画「返回 / 退格」图标，不再把 ic@ 标签当文字显示
patch("app/src/main/java/com/osfans/trime/ime/symbol/LiquidLayout.kt",
      '                        ui.mainText.text = presetKey?.label ?: ""\n',
      '                        val qiIcon = presetKey?.label?.takeIf { it.startsWith("ic@") }?.removePrefix("ic@")\n'
      '                            ?.takeIf { com.osfans.trime.qi.QiIcons.has(it) }\n'
      '                        ui.mainText.text = if (qiIcon != null) "" else presetKey?.label ?: ""\n'
      '                        if (qiIcon != null) {\n'
      '                            ui.root.minimumWidth = (ui.mainText.textSize * 2.4f).toInt()\n'
      '                            ui.root.foreground = object : android.graphics.drawable.Drawable() {\n'
      '                                override fun draw(canvas: android.graphics.Canvas) {\n'
      '                                    com.osfans.trime.qi.QiIcons.draw(\n'
      '                                        canvas, qiIcon, bounds.exactCenterX(), bounds.exactCenterY(),\n'
      '                                        ui.mainText.textSize * 1.2f, ui.mainText.currentTextColor,\n'
      '                                    )\n'
      '                                }\n'
      '                                override fun setAlpha(alpha: Int) {}\n'
      '                                override fun setColorFilter(colorFilter: android.graphics.ColorFilter?) {}\n'
      '                                @Deprecated("Deprecated in Java")\n'
      '                                override fun getOpacity() = android.graphics.PixelFormat.TRANSLUCENT\n'
      '                            }\n'
      '                        }\n')
patch("app/src/main/java/com/osfans/trime/ime/symbol/LiquidItemUi.kt",
      '            "key_back_color",\n', '            "liquid_key_back_color",\n', count=2)
patch("app/src/main/java/com/osfans/trime/ime/symbol/LiquidAdapter.kt",
      "                width = context.dp(scope.theme.liquidKeyboard.singleWidth)\n",
      "                val total = parent.width.takeIf { it > 0 } ?: context.resources.displayMetrics.widthPixels\n"
      "                val cols = (total / context.dp(scope.theme.liquidKeyboard.singleWidth)).coerceAtLeast(1)\n"
      "                width = total / cols - 2 * context.dp(scope.theme.liquidKeyboard.marginX.toInt())\n")
patch("app/src/main/java/com/osfans/trime/data/theme/ThemePrefs.kt",
      "            SELECTED_THEME,\n            \"trime\",", "            SELECTED_THEME,\n            \"yiqi.trime\",")
patch("app/src/main/java/com/osfans/trime/data/theme/ThemePrefs.kt",
      "            FOLLOW_SYSTEM_DAY_NIGHT,\n            false,", "            FOLLOW_SYSTEM_DAY_NIGHT,\n            true,")

# C6: 字号角色取自 design/tokens.json mobileKeyboard.typography（安卓列），避免散落魔法数
import json
TYPO = json.loads((ROOT.parent / "design/tokens.json").read_text())["mobileKeyboard"]["typography"]


def typo(name):
    v = TYPO[name]
    return v["android"] if isinstance(v, dict) else v


# C2, C6: 字母键随 Shift 显示小写 / 大写（主题里字母键不再写死大写 label，由 adjustCase 决定）；
# 单个大写字母用 letterUpper（墨迹高与小写对齐），单个数字 / 标点用 digits，其余保持主题字号
patch(KB + "KeyView.kt",
      "        val textSize = sp(key.keyTextSize.takeIf { it > 0 } ?: if (label.length > 1 && !label.isIconFont) keyboardView.keyLongTextSize else keyboardView.keyTextSize)\n",
      "        val qiSingle = label.length == 1 && !label.isIconFont\n"
      "        val textSize = sp(\n"
      "            key.keyTextSize.takeIf { it > 0 } ?: when {\n"
      "                label.length > 1 && !label.isIconFont -> keyboardView.keyLongTextSize\n"
      f"                qiSingle && label[0].isUpperCase() -> {typo('letterUpper')}f\n"
      f"                qiSingle && !label[0].isLetter() -> {typo('digits')}f\n"
      "                else -> keyboardView.keyTextSize\n"
      "            },\n"
      "        )\n")

# C6 P1: 浅色运行中切到深色后，表情面板（常驻窗口）不在屏幕上时收不到 refreshColors，
# 再打开仍是旧的黑字分类与底栏；每次挂上屏幕时按当前配色重新着色，底栏线框图标同步重绘
patch("app/src/main/java/com/osfans/trime/ime/symbol/LiquidWindow.kt",
      "    override fun onAttached() {}\n",
      "    override fun onAttached() {\n"
      "        if (::liquidLayout.isInitialized) liquidLayout.refreshColors()\n"
      "    }\n")
patch("app/src/main/java/com/osfans/trime/ime/symbol/LiquidLayout.kt",
      "        fixedKeyItems.forEach { it.refreshColors() }\n",
      "        fixedKeyItems.forEach {\n"
      "            it.refreshColors()\n"
      "            it.root.foreground?.invalidateSelf()\n"
      "            it.root.invalidate()\n"
      "        }\n")
# 表情分类标签用 panelTab 字号，不再继承候选字号（接近主字母大小）
patch("app/src/main/java/com/osfans/trime/ime/symbol/LiquidTabsUi.kt",
      "                textSize = theme.style.candidateTextSize\n",
      f"                textSize = {typo('panelTab')}f\n")

# C2 P1: 打字态候选栏右侧（展开箭头左侧）也保留「双 / 全」徽标：固定 36dp 触区，候选横滑不会挤掉它；
# 点击沿用 Qi_scheme 动作（保留当前拼音按新方案重解），状态与空闲态徽标同步
CU = "app/src/main/java/com/osfans/trime/ime/bar/ui/CandidateUi.kt"
patch(CU,
      "    override val root =\n        ctx.constraintLayout {\n            add(\n                unrollButton,\n                lParams(dp(40)) {\n",
      "    val schemeButton: ToolButton? =\n"
      "        scope.theme.toolBar.buttons.firstOrNull { it.action == \"Qi_scheme\" }?.let {\n"
      "            ToolButton(ctx, it.copy(foreground = it.foreground.copy(padding = 9)), scope)\n"
      "        }\n\n"
      "    override val root =\n        ctx.constraintLayout {\n            add(\n                unrollButton,\n                lParams(dp(36)) {\n")
patch(CU,
      "            add(\n                compatView,\n                lParams {\n                    centerVertically()\n"
      "                    startOfParent(dp(theme.style.candidatePadding / 2))\n                    before(unrollButton)\n",
      "            schemeButton?.let {\n"
      "                add(\n"
      "                    it,\n"
      "                    lParams(dp(36), matchParent) {\n"
      "                        centerVertically()\n"
      "                        before(unrollButton)\n"
      "                    },\n"
      "                )\n"
      "            }\n"
      "            add(\n                compatView,\n                lParams {\n                    centerVertically()\n"
      "                    startOfParent(dp(theme.style.candidatePadding / 2))\n                    before(schemeButton ?: unrollButton)\n")
patch(CU, "import splitties.views.dsl.core.add\n",
      "import splitties.views.dsl.core.add\nimport splitties.views.dsl.core.matchParent\n")
patch(CU, "        unrollButton.refreshColors()\n",
      "        unrollButton.refreshColors()\n        schemeButton?.refreshColors()\n")
IBD = "app/src/main/java/com/osfans/trime/ime/bar/InputBarDelegate.kt"
patch(IBD,
      "        CandidateUi(context, scope, candidate.view).apply {\n            unrollButton.apply {\n"
      "                onSwipe = swipeDownHideKeyboardCallback\n            }\n",
      "        CandidateUi(context, scope, candidate.view).apply {\n            unrollButton.apply {\n"
      "                onSwipe = swipeDownHideKeyboardCallback\n            }\n"
      "            schemeButton?.setOnClickListener {\n"
      "                commonKeyboardActionListener.listener.onAction(theme.resolveAction(\"Qi_scheme\"))\n"
      "            }\n")
patch(IBD, "                    alwaysUi.updateButtonsStyle(option, enabled)\n",
      "                    alwaysUi.updateButtonsStyle(option, enabled)\n"
      "                    candidateUi.schemeButton?.updateStyle(option, enabled)\n")
patch(IBD, "        alwaysUi.updateButtonsStyle(\"qi_flypy\", schema.id == com.osfans.trime.qi.QiSyncActivity.FLYPY)\n",
      "        alwaysUi.updateButtonsStyle(\"qi_flypy\", schema.id == com.osfans.trime.qi.QiSyncActivity.FLYPY)\n"
      "        candidateUi.schemeButton?.updateStyle(\"qi_flypy\", schema.id == com.osfans.trime.qi.QiSyncActivity.FLYPY)\n")
patch(IBD, "        alwaysUi.updateButtonsStyle(value.option, value.value)\n",
      "        alwaysUi.updateButtonsStyle(value.option, value.value)\n"
      "        candidateUi.schemeButton?.updateStyle(value.option, value.value)\n")

# F9（design/mobile-keyboard.json behaviors.swipeUpHint / longPressPopup，对标微信输入法 4.0.2）：
# 字母键与底行逗号上滑出键帽顶部副符号（swipe_up），长按弹出单行多选气泡（popup），左右拖选松手上屏。
# 上滑与长按选出的字符都直接上屏，不进拼音组合；正在拼音组合时先上屏当前候选再插入（与 iOS onDirectText 一致）。
patch(KB + "Key.kt",
      "        get() = labelSymbol.ifEmpty { longClick?.getLabel(parent) ?: \"\" }\n",
      "        get() = labelSymbol.ifEmpty {\n"
      "            (longClick ?: keyActions[KeyBehavior.SWIPE_UP])?.getLabel(parent)?.qiAsciiPunct(qiIsAsciiMode()) ?: \"\"\n"
      "        }\n")
patch(KB + "Key.kt",
      "fun String.toIconName(): String = replace(ICON_PREFIX, \"cmd_\")\n",
      "fun String.toIconName(): String = replace(ICON_PREFIX, \"cmd_\")\n\n"
      "/** 一炁：英文模式下，中文标点副符号显示与上屏都换成半角（同 iOS asciiHint，如逗号键上滑 。→ .） */\n"
      "fun String.qiAsciiPunct(ascii: Boolean): String = if (!ascii) {\n"
      "    this\n"
      "} else {\n"
      "    when (this) {\n"
      "        \"。\" -> \".\"\n"
      "        \"，\" -> \",\"\n"
      "        \"？\" -> \"?\"\n"
      "        \"！\" -> \"!\"\n"
      "        else -> this\n"
      "    }\n"
      "}\n\n"
      "fun qiIsAsciiMode(): Boolean = RimeDaemon.getFirstSessionOrNull()?.run { statusCached }?.isAsciiMode ?: false\n")
patch(KB + "CommonKeyboardActionListener.kt",
      "                    action.commit.isNotEmpty() -> {\n"
      "                        service.commitText(action.commit)\n"
      "                        false\n"
      "                    }\n",
      "                    action.commit.isNotEmpty() -> {\n"
      "                        // 一炁：上滑副符号 / 长按气泡选字直接上屏；拼音组合中先上屏当前候选再插入\n"
      "                        val qiStatus = rime.run { statusCached }\n"
      "                        val qiText = action.commit.qiAsciiPunct(qiStatus.isAsciiMode)\n"
      "                        if (qiStatus.isComposing) {\n"
      "                            service.postRimeJob { commitComposition() }\n"
      "                            service.postRimeJob { service.commitText(qiText) }\n"
      "                        } else {\n"
      "                            service.commitText(qiText)\n"
      "                        }\n"
      "                        false\n"
      "                    }\n")
# 手势判定：上滑 18dp 且纵向占优 1.25 倍进入上滑态，回到 -8dp 以内退出；横滑 16dp 且横向占优才移光标，
# 锁定移光标后不再判上滑；长按须在 12dp 内按住不动
patch(KB + "GestureFrame.kt",
      "                    if (!slideActivated) {\n"
      "                        if (abs(dx) >= swipeTravel) {\n",
      "                    if (!slideActivated) {\n"
      "                        if (abs(dx) >= qiDp(16f) && abs(dx) > abs(dy) * 1.25f && lastSwipeBehavior != KeyBehavior.SWIPE_UP) {\n")
patch(KB + "GestureFrame.kt",
      "                if (!isLongPressed) {\n"
      "                    val behavior = detectSwipe(dx, dy)\n"
      "                    if (behavior != lastSwipeBehavior) {\n"
      "                        lastSwipeBehavior = behavior\n"
      "                        if (behavior != KeyBehavior.CLICK) {\n"
      "                            onSwipe?.invoke(behavior)\n"
      "                        }\n"
      "                    }\n"
      "                }\n",
      "                if (!isLongPressed && !isRepeatable && abs(dx) + abs(dy) > 0f &&\n"
      "                    dx * dx + dy * dy >= qiDp(12f) * qiDp(12f)\n"
      "                ) {\n"
      "                    longPressJob?.cancel()\n"
      "                }\n\n"
      "                if (!isLongPressed && !slideActivated) {\n"
      "                    val behavior = detectSwipe(dx, dy)\n"
      "                    if (behavior != lastSwipeBehavior) {\n"
      "                        lastSwipeBehavior = behavior\n"
      "                        // 回到原键附近退出上滑时也通知，收起副符号预览\n"
      "                        onSwipe?.invoke(behavior)\n"
      "                    }\n"
      "                }\n")
patch(KB + "GestureFrame.kt",
      "        val distance = if (absDx > absDy) absDx else absDy\n",
      "        val qiUp = if (lastSwipeBehavior == KeyBehavior.SWIPE_UP) {\n"
      "            dy <= -qiDp(8f)\n"
      "        } else {\n"
      "            dy <= -qiDp(18f) && absDy > absDx * 1.25f\n"
      "        }\n"
      "        if (qiUp) {\n"
      "            swipeTriggered = true\n"
      "            return KeyBehavior.SWIPE_UP\n"
      "        }\n\n"
      "        val distance = if (absDx > absDy) absDx else absDy\n")
patch(KB + "GestureFrame.kt",
      "            if (dy > 0) KeyBehavior.SWIPE_DOWN else KeyBehavior.SWIPE_UP\n",
      "            if (dy > 0) {\n"
      "                KeyBehavior.SWIPE_DOWN\n"
      "            } else {\n"
      "                swipeTriggered = false\n"
      "                KeyBehavior.CLICK\n"
      "            }\n")
patch(KB + "GestureFrame.kt",
      "    private fun cancelJobs() {\n",
      "    private fun qiDp(v: Float): Float = v * resources.displayMetrics.density\n\n"
      "    private fun cancelJobs() {\n")
patch(KB + "KeyView.kt",
      "        onSwipe = { direction ->\n"
      "            setPressedState(true)\n"
      "            showPopupPreview(direction)\n"
      "        }\n",
      "        onSwipe = { direction ->\n"
      "            setPressedState(true)\n"
      "            if (direction == KeyBehavior.CLICK && !keyboardView.popupOnKeyPress) {\n"
      "                dismissPopupPreview()\n"
      "            } else {\n"
      "                showPopupPreview(direction)\n"
      "            }\n"
      "        }\n")
patch(KB + "KeyView.kt",
      "    private fun showPopupPreview(behavior: KeyBehavior = KeyBehavior.CLICK) {\n"
      "        if (!keyboardView.popupOnKeyPress) return\n"
      "        key.getPreviewText(behavior).takeIf { it.isNotEmpty() }?.let { previewText ->\n",
      "    private fun showPopupPreview(behavior: KeyBehavior = KeyBehavior.CLICK) {\n"
      "        // 上滑出副符号总显示单字预览；普通按下的预览仍由「按键时弹出提示」开关决定\n"
      "        if (behavior == KeyBehavior.CLICK) {\n"
      "            if (!keyboardView.popupOnKeyPress) return\n"
      "        } else if (!key.hasAction(behavior)) {\n"
      "            return\n"
      "        }\n"
      "        key.getPreviewText(behavior).qiAsciiPunct(qiIsAsciiMode()).takeIf { it.isNotEmpty() }?.let { previewText ->\n")
patch(KB + "KeyView.kt",
      "                    triggerAction.outAction?.let { action ->\n"
      "                        keyboardActionListener.onAction(theme.resolveAction(action))\n"
      "                        dismissPopupPreview()\n"
      "                    }\n",
      "                    triggerAction.outAction?.let { action ->\n"
      "                        keyboardActionListener.onAction(\n"
      "                            theme.resolveAction(com.osfans.trime.data.theme.model.KeyActionToken.Inline(commit = action)),\n"
      "                        )\n"
      "                    }\n"
      "                    // 下拖取消时没有选中项，气泡同样收起\n"
      "                    dismissPopupPreview()\n")
patch(KB + "KeyView.kt",
      "    private fun showPopupKeyboard() {\n"
      "        val popupKeys = key.popup\n",
      "    private fun showPopupKeyboard() {\n"
      "        // 一炁：popup 用 '|' 分隔中文 / 英文两组候选（逗号键：。？！、@… / .?!@;:），按当前中英模式取一组\n"
      "        val popupKeys = key.popup.let { all ->\n"
      "            val bar = all.indexOf(\"|\")\n"
      "            when {\n"
      "                bar < 0 -> all\n"
      "                qiIsAsciiMode() -> all.subList(bar + 1, all.size)\n"
      "                else -> all.subList(0, bar)\n"
      "            }\n"
      "        }\n")
# 长按气泡拖选的命中坐标：手势 x 相对 KeyView 左缘，而气泡定位用的 bounds 从可见键左缘（KeyView 左缘 + extraWidthLeft，
# 即并入行首空白 / 屏幕边缘的扩展热区）算起；不减去这段，a、q 等带扩展热区的键整体命中会错开（QA F9-ANDROID-01）
patch(KB + "KeyView.kt",
      "                popup.listener.onPopupAction(PopupAction.ChangeFocusAction(id, x, y))\n",
      "                popup.listener.onPopupAction(PopupAction.ChangeFocusAction(id, x - key.extraWidthLeft, y))\n")
# 起拖锚点取真实按下点：气泡一弹出就用按下点同步一次焦点（PopupKeyboardUi 以首次焦点坐标为锚点），
# 这样按下点 ±8dp 内微抖保持默认项，长按后第一帧就快拖到远处的候选也能立即命中
patch(KB + "GestureFrame.kt",
      "    private fun qiDp(v: Float): Float = v * resources.displayMetrics.density\n",
      "    private fun qiDp(v: Float): Float = v * resources.displayMetrics.density\n\n"
      "    protected val qiDownX: Float get() = startX\n"
      "    protected val qiDownY: Float get() = startY\n")
patch(KB + "KeyView.kt",
      "            if (key.popup.isNotEmpty()) {\n"
      "                dismissPopupPreview()\n"
      "                showPopupKeyboard()\n",
      "            if (key.popup.isNotEmpty()) {\n"
      "                dismissPopupPreview()\n"
      "                showPopupKeyboard()\n"
      "                popup.listener.onPopupAction(PopupAction.ChangeFocusAction(id, qiDownX - key.extraWidthLeft, qiDownY))\n")
POP = "app/src/main/java/com/osfans/trime/ime/popup/"
# 长按气泡不再先垫一个空白预览块；顶行键的预览不超出键盘顶部
patch(POP + "PopupDelegate.kt",
      "        showingEntryUi[viewId]?.setText(\"\") ?: showPopup(viewId, \"\", bounds)\n",
      "        showingEntryUi.remove(viewId)?.let {\n"
      "            dismissJobs.remove(viewId)?.cancel()\n"
      "            root.removeView(it.root)\n"
      "            freeEntryUi.add(it)\n"
      "        }\n")
patch(POP + "PopupDelegate.kt",
      "                    topMargin = bounds.bottom - popupHeight - popupBottomMargin\n",
      "                    topMargin = maxOf(rootBounds.top, bounds.bottom - popupHeight - popupBottomMargin) - rootBounds.top\n")
patch(POP + "PopupDelegate.kt",
      "                    leftMargin = (bounds.left + bounds.right - popupWidth) / 2\n",
      "                    leftMargin = (bounds.left + bounds.right - popupWidth) / 2 - rootBounds.left\n")
# 默认项用 '^' 前缀标记（取自 mobile-keyboard.json defaultIndex）
patch(POP + "PopupDelegate.kt",
      "    private fun reallyShowKeyboard(viewId: Int, keys: List<String>, bounds: Rect) {\n"
      "        val labels = keys\n",
      "    private fun reallyShowKeyboard(viewId: Int, marked: List<String>, bounds: Rect) {\n"
      "        val qiDefault = marked.indexOfFirst { it.length > 1 && it.startsWith(\"^\") }.coerceAtLeast(0)\n"
      "        val keys = marked.map { if (it.length > 1 && it.startsWith(\"^\")) it.substring(1) else it }\n"
      "        val labels = keys\n")
patch(POP + "PopupDelegate.kt",
      "            keys,\n"
      "            labels,\n"
      "        )\n"
      "        showPopupContainer(viewId, keyboardUi)\n",
      "            keys,\n"
      "            labels,\n"
      "            qiDefault,\n"
      "        )\n"
      "        showPopupContainer(viewId, keyboardUi)\n")
# 单行微信风气泡：候选按配置顺序排成一行，默认项对准被按的键，左右夹在键盘宽度内、顶部不超出键盘；
# 外框圆角 10dp，选中项品牌绿圆角块白字；手指明显下拖取消高亮（松手不输入），拖回恢复
patch(POP + "PopupKeyboardUi.kt",
      "    private val labels: List<String>,\n"
      ") : PopupContainerUi(",
      "    private val labels: List<String>,\n"
      "    private val qiDefault: Int = 0,\n"
      ") : PopupContainerUi(")
patch(POP + "PopupKeyboardUi.kt",
      "        rowCount = ceil(keyCount / 5).toInt()\n"
      "        columnCount = (keyCount / rowCount).roundToInt()\n\n"
      "        focusRow = 0\n"
      "        focusColumn = calcInitialFocusedColumn(columnCount, keyWidth, outerBounds, triggerBounds)\n",
      "        rowCount = 1\n"
      "        columnCount = keyCount.toInt()\n\n"
      "        focusRow = 0\n"
      "        focusColumn = qiDefault.coerceIn(0, columnCount - 1)\n")
patch(POP + "PopupKeyboardUi.kt",
      "    override val offsetX = ((triggerBounds.width() - keyWidth) / 2) - (keyWidth * focusColumn)\n"
      "    override val offsetY = (triggerBounds.height() - popupHeight) - (keyHeight * (rowCount - 1))\n\n"
      "    private val columnOrder = createColumnOrder(columnCount, focusColumn)\n",
      "    override val offsetX = (((triggerBounds.width() - keyWidth) / 2) - (keyWidth * focusColumn)).let { ox ->\n"
      "        val w = keyWidth * columnCount\n"
      "        val left = (triggerBounds.left + ox).coerceIn(outerBounds.left, maxOf(outerBounds.left, outerBounds.right - w))\n"
      "        left - triggerBounds.left\n"
      "    }\n"
      "    override val offsetY = maxOf(outerBounds.top - triggerBounds.top, triggerBounds.height() - popupHeight)\n\n"
      "    private val qiKeyBottom = triggerBounds.height() - offsetY\n"
      "    private val qiBottomRow = triggerBounds.bottom >= outerBounds.bottom - ctx.dp(16)\n"
      "    private val qiAbsTop = triggerBounds.top + offsetY\n"
      "    private var qiStartX: Float? = null\n"
      "    private var qiMoved = false\n\n"
      "    private val columnOrder = IntArray(columnCount) { it }\n")
patch(POP + "PopupKeyboardUi.kt",
      "    private val inactiveBackground = GradientDrawable().apply {\n"
      "        cornerRadius = radius\n",
      "    private val inactiveBackground = GradientDrawable().apply {\n"
      "        cornerRadius = ctx.dp(10f)\n")
patch(POP + "PopupKeyboardUi.kt",
      "    private val focusBackground = GradientDrawable().apply {\n"
      "        cornerRadius = radius\n"
      "        setColor(scope.colors.hilitedPopupBackColor)\n"
      "    }\n",
      "    private val focusBackground = GradientDrawable().apply {\n"
      "        cornerRadius = ctx.dp(7f)\n"
      "        setColor(scope.colors.hilitedPopupBackColor)\n"
      "    }\n"
      "    private val qiFocusDrawable = android.graphics.drawable.InsetDrawable(focusBackground, ctx.dp(3))\n")
patch(POP + "PopupKeyboardUi.kt",
      "            root.background = focusBackground\n",
      "            root.background = qiFocusDrawable\n")
patch(POP + "PopupKeyboardUi.kt",
      "    override fun onChangeFocus(x: Float, y: Float): Boolean {\n",
      "    override fun onChangeFocus(x: Float, y: Float): Boolean {\n"
      "        val absY = qiAbsTop + y\n"
      "        val cancelled = y - qiKeyBottom > ctx.dp(72) ||\n"
      "            absY > outerBounds.bottom + ctx.dp(12) ||\n"
      "            (!qiBottomRow && absY > outerBounds.bottom - ctx.dp(6))\n"
      "        // 气泡被夹回屏内时默认项不一定正对手指：横向移动不足 8dp 前保持默认项，之后按手指所在可见格命中\n"
      "        val startX = qiStartX ?: x.also { qiStartX = it }\n"
      "        if (!qiMoved && kotlin.math.abs(x - startX) >= ctx.dp(8)) qiMoved = true\n"
      "        val target = when {\n"
      "            cancelled -> -1\n"
      "            !qiMoved -> focusColumn\n"
      "            else -> limitIndex(floor(x / keyWidth).toInt(), columnCount)\n"
      "        }\n"
      "        if (target != focusedIndex) {\n"
      "            markInactive(focusedIndex)\n"
      "            if (target >= 0) {\n"
      "                markFocus(target)\n"
      "                com.osfans.trime.qi.QiHaptics.selection(root)\n"
      "            }\n"
      "            focusedIndex = target\n"
      "        }\n"
      "        return false\n"
      "    }\n\n"
      "    @Suppress(\"unused\")\n"
      "    private fun upstreamOnChangeFocus(x: Float, y: Float): Boolean {\n")

# F11: 回车键按输入框类型显示「发送 / 搜索 / 前往」并真正执行，与 iOS returnKeyType 一致。
# 多行输入框一律带 IME_FLAG_NO_ENTER_ACTION（TextView 自动加），上游据此在微信、QQ 等聊天框里只显示「换行」。
# TextView 只会自动补 NEXT / DONE，SEND / SEARCH / GO 只可能是应用自己声明的：带这三种动作时不理会
# NO_ENTER_ACTION，键帽与动作都按声明来（标签与动作共用 resolve，始终一致）；
# 记事本、备忘录的多行框是自动补的 DONE / NEXT 或没有动作，仍然显示「换行」并插入换行符。
# 拼音组合态回车由 Rime 上屏原文，不经过这里（不变）。
EEA = "app/src/main/java/com/osfans/trime/ime/core/EditorEnterAction"
patch(EEA + ".kt",
      "        if (inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_NULL ||\n"
      "            imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0\n"
      "        ) {\n"
      "            return null\n"
      "        }\n",
      "        if (inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_NULL) return null\n"
      "        if (imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0) {\n"
      "            return (imeOptions and EditorInfo.IME_MASK_ACTION).takeIf {\n"
      "                it == EditorInfo.IME_ACTION_SEND || it == EditorInfo.IME_ACTION_SEARCH || it == EditorInfo.IME_ACTION_GO\n"
      "            }\n"
      "        }\n")
patch(EEA.replace("/main/", "/test/") + "Test.kt",
      '        "NO_ENTER_ACTION suppresses both standard and custom actions regardless of label mode" {\n'
      "            for (custom in listOf(false, true)) {\n"
      "                val action = EditorEnterAction.resolve(\n"
      "                    InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE,\n"
      "                    EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_ENTER_ACTION,\n"
      "                    if (custom) 42 else EditorInfo.IME_ACTION_UNSPECIFIED,\n"
      "                    if (custom) \"Approve\" else null,\n"
      "                )\n"
      "                action shouldBe null\n"
      "                for (mode in 0..3) enterLabel(action, \"Approve\", mode) shouldBe \"Theme return\"\n"
      "            }\n"
      "        }\n",
      '        "NO_ENTER_ACTION keeps app-declared Send, Search and Go (chat boxes) but drops custom IDs" {\n'
      "            val multi = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE\n"
      "            for (id in listOf(EditorInfo.IME_ACTION_SEND, EditorInfo.IME_ACTION_SEARCH, EditorInfo.IME_ACTION_GO)) {\n"
      "                for (custom in listOf(false, true)) {\n"
      "                    val action = EditorEnterAction.resolve(\n"
      "                        multi,\n"
      "                        id or EditorInfo.IME_FLAG_NO_ENTER_ACTION,\n"
      "                        if (custom) 42 else EditorInfo.IME_ACTION_UNSPECIFIED,\n"
      "                        if (custom) \"Approve\" else null,\n"
      "                    )\n"
      "                    action shouldBe id\n"
      "                    enterLabel(action, \"Approve\", 0) shouldBe enterThemeLabels[id]\n"
      "                }\n"
      "            }\n"
      "        }\n\n"
      '        "NO_ENTER_ACTION on notes-style editors (auto DONE / NEXT, none) still inserts a newline" {\n'
      "            val multi = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE\n"
      "            for (id in listOf(EditorInfo.IME_ACTION_DONE, EditorInfo.IME_ACTION_NEXT, EditorInfo.IME_ACTION_PREVIOUS,\n"
      "                EditorInfo.IME_ACTION_NONE, EditorInfo.IME_ACTION_UNSPECIFIED)) {\n"
      "                val action = EditorEnterAction.resolve(multi, id or EditorInfo.IME_FLAG_NO_ENTER_ACTION, 0, null)\n"
      "                action shouldBe null\n"
      "                for (mode in 0..3) enterLabel(action, \"Approve\", mode) shouldBe \"Theme return\"\n"
      "            }\n"
      "        }\n")

# F12: 键盘可见性通知词库同步：键盘展开 / 打字期间不让同步把 Rime 拉进维护态（否则拼音会漏出单个小写字母），
# 键盘收起或输入法销毁后才放行。QiDict.setKeyboardVisible 是进程级开关，重复调用无副作用。
IMS = "app/src/main/java/com/osfans/trime/ime/core/TrimeInputMethodService.kt"
patch(IMS,
      "        Timber.d(\"onStartInputView: restarting=$restarting\")\n",
      "        Timber.d(\"onStartInputView: restarting=$restarting\")\n"
      "        com.osfans.trime.qi.QiDict.setKeyboardVisible(true)\n")
patch(IMS,
      "        Timber.d(\"onFinishInputView: finishingInput=$finishingInput\")\n",
      "        Timber.d(\"onFinishInputView: finishingInput=$finishingInput\")\n"
      "        com.osfans.trime.qi.QiDict.setKeyboardVisible(false)\n")
patch(IMS,
      "    override fun onDestroy() {\n"
      "        InputFeedbackManager.destroy()\n",
      "    override fun onDestroy() {\n"
      "        com.osfans.trime.qi.QiDict.setKeyboardVisible(false)\n"
      "        InputFeedbackManager.destroy()\n")
# F15: 全新首装空白键盘。首次部署未完成时 ThemeScope 为空，onCreateInputView 跳过建键盘；部署完成后
# ThemeManager.init 在注册主题监听之前就装好了主题（首次 fireChange 没有听众），随后 DeployMessage 触发的
# selectTheme 又因主题未变而不通知，框架也不会再调 onCreateInputView——键盘一直只剩空底栏，只能杀进程。
# 修复：Rime 就绪 / 部署成功后若真实键盘仍未建，就补建并对当前输入框补一次 onStartInputView；
# 兜底：onStartInputView 发现键盘未建且 ThemeScope 已就绪时就地补建。已建好的常规路径不受影响。
patch(IMS,
      "                ColorManager.addOnChangedListener(onColorChangeListener)\n"
      "            }\n",
      "                ColorManager.addOnChangedListener(onColorChangeListener)\n"
      "                ContextCompat.getMainExecutor(this@TrimeInputMethodService).execute { qiAttachDeferredInputView() }\n"
      "            }\n")
patch(IMS,
      "                    lifecycleScope.launch { ThemeManager.selectTheme(themeId) }\n",
      "                    lifecycleScope.launch {\n"
      "                        ThemeManager.selectTheme(themeId)\n"
      "                        qiAttachDeferredInputView()\n"
      "                    }\n")
patch(IMS,
      "    private fun replaceInputView(scope: ThemeScope): InputView {\n",
      "    private fun qiAttachDeferredInputView() {\n"
      "        if (inputView != null) return\n"
      "        val scope = themeScope ?: return\n"
      "        Timber.i(\"YiQi: ThemeScope ready; attaching deferred input view\")\n"
      "        replaceInputViews(scope)\n"
      "        val info = currentInputEditorInfo\n"
      "        if (isInputViewShown && info != null) onStartInputView(info, false)\n"
      "    }\n\n"
      "    private fun replaceInputView(scope: ThemeScope): InputView {\n")
patch(IMS,
      "        val (useVirtualKeyboard, useCandidatesView) =\n"
      "            inputDeviceManager.evaluateOnStartInputView(attribute, this)\n",
      "        if (inputView == null) {\n"
      "            themeScope?.let {\n"
      "                Timber.i(\"YiQi: input view missing on start; attaching now\")\n"
      "                replaceInputViews(it)\n"
      "            }\n"
      "        }\n"
      "        val (useVirtualKeyboard, useCandidatesView) =\n"
      "            inputDeviceManager.evaluateOnStartInputView(attribute, this)\n")

# QA F17：无编辑器焦点时（如 Gboard 在用、切回一炁再开系统设置）补建键盘，currentInputEditorInfo 为 null，
# 上游 replaceInputViews 直接把它传给 updateEnterKeyLabel 读 inputType 而崩溃。为 null 时跳过回车标签，等 onStartInputView 再更新。
patch(IMS,
      "        inputView?.updateEnterKeyLabel(currentInputEditorInfo)\n",
      "        currentInputEditorInfo?.let { inputView?.updateEnterKeyLabel(it) }\n")

# F12: 连打 rollover（同 iOS KeyboardView.touchesBegan）：A 键未抬起时 B 键按下，A 若还是普通按下态
# （没弹长按气泡、没进横滑移光标、不是退格等连发键、不是 Shift 等修饰键），立即取消 A 的长按计时并按普通点击结算
# （已在上滑预览的按上滑副符号结算）；A 之后的移动与抬起不再触发任何动作。
# 否则 A 指稍一滞留就会到长按时限，弹出大写气泡并在松手时把大写字母直接上屏。
patch(KB + "GestureFrame.kt",
      "    private var swipeTriggered = false\n",
      "    private var swipeTriggered = false\n"
      "    private var qiDown = false\n"
      "    private var qiSettled = false\n")
patch(KB + "GestureFrame.kt",
      "                lastSwipeBehavior = KeyBehavior.CLICK\n\n"
      "                drawableHotspotChanged(x, y)\n",
      "                lastSwipeBehavior = KeyBehavior.CLICK\n"
      "                qiDown = true\n"
      "                qiSettled = false\n\n"
      "                drawableHotspotChanged(x, y)\n")
patch(KB + "GestureFrame.kt",
      "            MotionEvent.ACTION_MOVE -> {\n"
      "                if (!isEnabled) return false\n",
      "            MotionEvent.ACTION_MOVE -> {\n"
      "                if (!isEnabled) return false\n"
      "                if (qiSettled) return true\n")
patch(KB + "GestureFrame.kt",
      "            MotionEvent.ACTION_UP -> {\n",
      "            MotionEvent.ACTION_UP -> {\n"
      "                qiDown = false\n"
      "                if (qiSettled) {\n"
      "                    isPressed = false\n"
      "                    cancelJobs()\n"
      "                    return true\n"
      "                }\n")
patch(KB + "GestureFrame.kt",
      "            MotionEvent.ACTION_CANCEL -> {\n"
      "                isPressed = false\n",
      "            MotionEvent.ACTION_CANCEL -> {\n"
      "                qiDown = false\n"
      "                isPressed = false\n")
patch(KB + "GestureFrame.kt",
      "    protected val qiDownY: Float get() = startY\n",
      "    protected val qiDownY: Float get() = startY\n\n"
      "    /** 一炁 rollover：别的键按下时调用；只结算仍按着、未长按 / 未横滑 / 非连发的这一下 */\n"
      "    fun qiSettleRollover() {\n"
      "        if (!qiDown || qiSettled || isLongPressed || slideActivated || isRepeatable) return\n"
      "        longPressJob?.cancel()\n"
      "        // 带双击动作的键不提前结算（会打乱双击判定），只保证不会误触发长按\n"
      "        if (hasDouble || hasLazyDouble) return\n"
      "        qiSettled = true\n"
      "        isPressed = false\n"
      "        dispatchBehavior(if (swipeTriggered) lastSwipeBehavior else KeyBehavior.CLICK, false)\n"
      "    }\n")
patch(KB + "KeyView.kt",
      "        onPress = {\n"
      "            if (keyboard.firstPressedKeyIndex == -1) keyboard.firstPressedKeyIndex = id\n",
      "        onPress = {\n"
      "            // 一炁 rollover：先结算其他仍按着的普通键，再处理本键（结算会把 firstPressedKeyIndex 复位）\n"
      "            for (i in 0 until keyboardView.childCount) {\n"
      "                (keyboardView.getChildAt(i) as? KeyView)?.takeIf { it !== this }?.qiRollover()\n"
      "            }\n"
      "            if (keyboard.firstPressedKeyIndex == -1) keyboard.firstPressedKeyIndex = id\n")
patch(KB + "KeyView.kt",
      "    fun setPressedState(pressed: Boolean) {\n",
      "    /** 只结算普通键：Shift 等修饰键按住时仍可与其他键组合 */\n"
      "    fun qiRollover() {\n"
      "        if (key.click?.isModifierKey == true) return\n"
      "        qiSettleRollover()\n"
      "    }\n\n"
      "    fun setPressedState(pressed: Boolean) {\n")
# F12: 长按气泡选字直接走 listener，绕过了普通键 processKeyAction 里的 refreshModifier()，
# 「单击 Shift → 长按气泡选字」后单次 Shift 会残留到下一个键。选出字符后同样清除单次 Shift；
# refreshModifier 只复位未锁定的修饰键，锁定大写保留（同 iOS KeyboardView.commitPopupPick）。下拖取消没有选字，不清。
patch(KB + "KeyView.kt",
      "                        keyboardActionListener.onAction(\n"
      "                            theme.resolveAction(com.osfans.trime.data.theme.model.KeyActionToken.Inline(commit = action)),\n"
      "                        )\n"
      "                    }\n",
      "                        keyboardActionListener.onAction(\n"
      "                            theme.resolveAction(com.osfans.trime.data.theme.model.KeyActionToken.Inline(commit = action)),\n"
      "                        )\n"
      "                        if (keyboard.refreshModifier()) keyboardView.invalidateAllKeys()\n"
      "                    }\n")

# F16（design/mobile-keyboard.json behaviors.backspaceSwipeClear / antiMistouch，与 iOS KeyboardView 1:1）：
# 主键盘四页（26 键 / 数字符号 / 九宫格数字 / 全符号）的退格键改用 5 态状态机：
#   pending：按下不删字，400ms 后转 repeating；松手删 1 字
#   repeating：立即删 1 字，此后每 80ms 删 1 字，手指移出退格热区（四周外扩 8dp）暂停；本次触摸不再能转为清空
#   上滑 > 6dp 且 up ≥ |dx|×0.75：立即暂停连删计时（回到 6dp 以内且在热区内再计时），慢拉途中不会被连删抢跑；
#     400ms 到期时再用最新触点复核：仍在热区且 up ≤ 6dp 才进入 repeating，否则保持 pending、不锁死清空
#   armed：上滑 ≥ 20dp 且 up ≥ |dx|（覆盖 45° 拇指斜上弧线），取消连删并在退格正上方弹出「清空」预览、轻震，松手复核后清空
#   cancelled：armed 后回拖到 up < 8dp 或 up < |dx|×0.75、多指竞争、切页 / 触摸取消，收起预览且零删除
#   抬指（UP）结算前，pending / armed 先用抬指终点重新判定一次：快甩最后一帧没到阈值、终点到了也清空（预览停留约 120ms 再收）；
#     MOVE 曾 armed、终点已回拖则取消，不误清
# 只有原始触点就在退格键上的单指手势能清空（滑入退格、rollover 结算都不会触发）；密码框禁用（QiClear.isSecure）。
# 表情面板底栏的退格是液体键盘自己的按键，不经过 KeyView，保持纯退格。
GF = KB + "GestureFrame.kt"
patch(GF,
      "    private var qiDown = false\n    private var qiSettled = false\n",
      "    private var qiDown = false\n    private var qiSettled = false\n"
      "    private var qiSlideMoved = false\n"
      "    private var qiBs = QI_BS_NONE\n"
      "    private var qiClearAllowed = false\n"
      "    private var qiRepeatPaused = false\n"
      "    private var qiBsJob: Job? = null\n"
      "    private var qiLastX = 0f\n"
      "    private var qiLastY = 0f\n")
patch(GF,
      "    var hasPopup = false\n",
      "    var hasPopup = false\n\n"
      "    /** 主键盘四页的退格键：启用上滑清空状态机 */\n"
      "    var qiClearKey = false\n"
      "    var qiCanClear: () -> Boolean = { false }\n"
      "    var qiOtherPointerDown: () -> Boolean = { false }\n"
      "    var onQiClearPreview: ((Boolean) -> Unit)? = null\n"
      "    var onQiClear: (() -> Unit)? = null\n"
      "    /** 横滑移光标起滑距离：字母等普通键 24dp，空格键 16dp */\n"
      "    var qiSlideTravelDp = 16f\n"
      "    val qiIsDown: Boolean get() = qiDown\n")
patch(GF,
      "                qiDown = true\n                qiSettled = false\n",
      "                qiDown = true\n                qiSettled = false\n"
      "                qiSlideMoved = false\n"
      "                qiLastX = x\n"
      "                qiLastY = y\n")
patch(GF,
      "                if (hasLongPress || isRepeatable || hasPopup) {\n"
      "                    startLongPressJob(currentTouchId)\n"
      "                }\n",
      "                if (qiClearKey) {\n"
      "                    qiBs = QI_BS_PENDING\n"
      "                    qiRepeatPaused = false\n"
      "                    qiClearAllowed = !qiOtherPointerDown()\n"
      "                    qiScheduleRepeat(currentTouchId)\n"
      "                    return true\n"
      "                }\n"
      "                if (hasLongPress || isRepeatable || hasPopup) {\n"
      "                    startLongPressJob(currentTouchId)\n"
      "                }\n")
patch(GF,
      "                if (qiSettled) return true\n                drawableHotspotChanged(x, y)\n",
      "                if (qiSettled) return true\n"
      "                if (qiBs != QI_BS_NONE) {\n"
      "                    qiMoveBackspace(x, y)\n"
      "                    return true\n"
      "                }\n"
      "                drawableHotspotChanged(x, y)\n")
# 横滑移光标：按起始键判定（字母 24dp / 空格 16dp），起滑点即计步原点——再走满一步才真正移动光标并消费原键；
# 进入横滑预备态但一步没动就松手，按普通点击结算，不吞键
patch(GF, "abs(dx) >= qiDp(16f) && abs(dx) > abs(dy) * 1.25f", "abs(dx) >= qiDp(qiSlideTravelDp) && abs(dx) > abs(dy) * 1.25f")
patch(GF,
      "                            slideActivated = true\n                            lastX = startX\n",
      "                            slideActivated = true\n                            lastX = x\n")
patch(GF,
      "                            onSlide?.invoke(step, x, y)\n                            lastX = x\n",
      "                            onSlide?.invoke(step, x, y)\n                            lastX = x\n"
      "                            qiSlideMoved = true\n")
patch(GF,
      "                if (qiSettled) {\n"
      "                    isPressed = false\n"
      "                    cancelJobs()\n"
      "                    return true\n"
      "                }\n",
      "                if (qiSettled) {\n"
      "                    isPressed = false\n"
      "                    cancelJobs()\n"
      "                    return true\n"
      "                }\n"
      "                if (qiBs != QI_BS_NONE) {\n"
      "                    isPressed = false\n"
      "                    // 抬指终点复核：快甩最后一帧 MOVE 可能还没到阈值，回拖也可能只发生在最后一段\n"
      "                    val qiArmedBefore = qiBs == QI_BS_ARMED\n"
      "                    if (qiBs == QI_BS_PENDING || qiBs == QI_BS_ARMED) qiMoveBackspace(x, y)\n"
      "                    cancelJobs()\n"
      "                    qiEndBackspace(true, lingerPreview = !qiArmedBefore && qiBs == QI_BS_ARMED)\n"
      "                    return true\n"
      "                }\n")
patch(GF,
      "                if (slideActivated) {\n"
      "                    onSlide?.invoke(0, x, y)\n"
      "                    onCancel?.invoke()\n"
      "                    return true\n"
      "                }\n",
      "                if (slideActivated) {\n"
      "                    onSlide?.invoke(0, x, y)\n"
      "                    if (qiSlideMoved) {\n"
      "                        onCancel?.invoke()\n"
      "                    } else {\n"
      "                        dispatchBehavior(KeyBehavior.CLICK, false)\n"
      "                    }\n"
      "                    return true\n"
      "                }\n")
patch(GF,
      "            MotionEvent.ACTION_CANCEL -> {\n                qiDown = false\n",
      "            MotionEvent.ACTION_CANCEL -> {\n                qiDown = false\n"
      "                if (qiBs != QI_BS_NONE) qiEndBackspace(false)\n")
patch(GF,
      "    fun qiSettleRollover() {\n",
      "    fun qiSettleRollover() {\n"
      "        // 退格按住时别的手指落下：已弹「清空」预览的直接取消（零删除），否则本次触摸不再能转为清空\n"
      "        if (qiBs != QI_BS_NONE) {\n"
      "            if (qiBs == QI_BS_ARMED) qiCancelBackspace() else qiClearAllowed = false\n"
      "            return\n"
      "        }\n")
patch(GF,
      "    private fun cancelJobs() {\n        longPressJob?.cancel()\n",
      "    private fun qiScheduleRepeat(id: Int) {\n"
      "        qiBsJob?.cancel()\n"
      "        qiBsJob = lifecycleScope.launch {\n"
      "            delay(QI_REPEAT_DELAY_MS)\n"
      "            if (touchId != id || qiBs != QI_BS_PENDING || qiRepeatPaused) return@launch\n"
      "            // 到期复核最新触点：已向上拉超过 6dp 或滑出退格热区时不进入连删、不锁死清空，等回到热区再计时\n"
      "            if (!qiInHotZone() || startY - qiLastY > qiDp(QI_PAUSE_DP)) {\n"
      "                qiRepeatPaused = true\n"
      "                return@launch\n"
      "            }\n"
      "            qiBs = QI_BS_REPEATING\n"
      "            qiClearAllowed = false\n"
      "            isLongPressed = true\n"
      "            while (true) {\n"
      "                if (qiInHotZone()) {\n"
      "                    if (vibrateOnKeyRepeat) InputFeedbackManager.keyPressVibrate(this@GestureFrame)\n"
      "                    dispatchBehavior(KeyBehavior.CLICK, true)\n"
      "                }\n"
      "                delay(QI_REPEAT_INTERVAL_MS)\n"
      "            }\n"
      "        }\n"
      "    }\n\n"
      "    private fun qiInHotZone(): Boolean {\n"
      "        val slop = qiDp(8f)\n"
      "        return qiLastX >= -slop && qiLastX <= width + slop && qiLastY >= -slop && qiLastY <= height + slop\n"
      "    }\n\n"
      "    private fun qiMoveBackspace(x: Float, y: Float) {\n"
      "        qiLastX = x\n"
      "        qiLastY = y\n"
      "        val dx = x - startX\n"
      "        val up = startY - y\n"
      "        when (qiBs) {\n"
      "            QI_BS_PENDING -> when {\n"
      "                qiClearAllowed && up >= qiDp(QI_CLEAR_DP) && up >= abs(dx) * QI_CLEAR_DOMINANCE && qiCanClear() -> {\n"
      "                    qiBs = QI_BS_ARMED\n"
      "                    qiBsJob?.cancel()\n"
      "                    onQiClearPreview?.invoke(true)\n"
      "                    if (vibrateOnKeyPress) InputFeedbackManager.keyPressVibrate(this)\n"
      "                }\n"
      "                up > qiDp(QI_PAUSE_DP) && up >= abs(dx) * 0.75f -> if (!qiRepeatPaused) {\n"
      "                    qiRepeatPaused = true\n"
      "                    qiBsJob?.cancel()\n"
      "                }\n"
      "                qiRepeatPaused && up <= qiDp(QI_PAUSE_DP) && qiInHotZone() -> {\n"
      "                    qiRepeatPaused = false\n"
      "                    qiScheduleRepeat(touchId)\n"
      "                }\n"
      "            }\n"
      "            QI_BS_ARMED -> if (up < qiDp(8f) || up < abs(dx) * 0.75f) qiCancelBackspace()\n"
      "        }\n"
      "    }\n\n"
      "    private fun qiCancelBackspace() {\n"
      "        qiBsJob?.cancel()\n"
      "        if (qiBs == QI_BS_ARMED) onQiClearPreview?.invoke(false)\n"
      "        qiBs = QI_BS_CANCELLED\n"
      "        qiClearAllowed = false\n"
      "        isPressed = false\n"
      "    }\n\n"
      "    /** 松手（fire）或触摸取消时结算：pending 删 1 字，armed 复核后清空，其余状态零删除 */\n"
      "    private fun qiEndBackspace(fire: Boolean, lingerPreview: Boolean = false) {\n"
      "        val phase = qiBs\n"
      "        qiBs = QI_BS_NONE\n"
      "        qiBsJob?.cancel()\n"
      "        qiRepeatPaused = false\n"
      "        isLongPressed = false\n"
      "        if (phase == QI_BS_ARMED) {\n"
      "            // 抬指瞬间才进入清空的快甩：「清空」预览停留约 120ms 再收（不阻塞清空与「撤回」胶囊）\n"
      "            if (lingerPreview) {\n"
      "                postDelayed({ if (qiBs != QI_BS_ARMED) onQiClearPreview?.invoke(false) }, QI_CLEAR_LINGER_MS)\n"
      "            } else {\n"
      "                onQiClearPreview?.invoke(false)\n"
      "            }\n"
      "        }\n"
      "        when {\n"
      "            fire && phase == QI_BS_PENDING -> dispatchBehavior(KeyBehavior.CLICK, false)\n"
      "            fire && phase == QI_BS_ARMED && qiCanClear() -> {\n"
      "                onCancel?.invoke()\n"
      "                onQiClear?.invoke()\n"
      "            }\n"
      "            else -> onCancel?.invoke()\n"
      "        }\n"
      "    }\n\n"
      "    override fun onDetachedFromWindow() {\n"
      "        // 切页 / 收起键盘时视图被摘下：本次退格手势作废，不再连删\n"
      "        if (qiBs != QI_BS_NONE) qiEndBackspace(false)\n"
      "        super.onDetachedFromWindow()\n"
      "    }\n\n"
      "    private fun cancelJobs() {\n        longPressJob?.cancel()\n        qiBsJob?.cancel()\n")
patch(GF,
      "    companion object {\n        private val swipeTravel",
      "    companion object {\n"
      "        private const val QI_BS_NONE = 0\n"
      "        private const val QI_BS_PENDING = 1\n"
      "        private const val QI_BS_REPEATING = 2\n"
      "        private const val QI_BS_ARMED = 3\n"
      "        private const val QI_BS_CANCELLED = 4\n"
      "        private const val QI_REPEAT_DELAY_MS = 400L\n"
      "        private const val QI_REPEAT_INTERVAL_MS = 80L\n"
      "        private const val QI_CLEAR_DP = 20f\n"
      "        private const val QI_CLEAR_DOMINANCE = 1.0f\n"
      "        private const val QI_PAUSE_DP = 6f\n"
      "        private const val QI_CLEAR_LINGER_MS = 120L\n"
      "        private val swipeTravel")
KV = KB + "KeyView.kt"
patch(KV,
      "        hasPopup = key.popup.isNotEmpty()\n",
      "        hasPopup = key.popup.isNotEmpty()\n"
      "        qiClearKey = isRepeatable && key.click?.code == KeyEvent.KEYCODE_DEL\n"
      "        qiSlideTravelDp = if (key.click?.code == KeyEvent.KEYCODE_SPACE) 16f else 24f\n"
      "        qiCanClear = { com.osfans.trime.qi.QiClear.canClear(service) }\n"
      "        qiOtherPointerDown = {\n"
      "            (0 until keyboardView.childCount).any { i ->\n"
      "                (keyboardView.getChildAt(i) as? KeyView)?.let { it !== this && it.qiIsDown } == true\n"
      "            }\n"
      "        }\n"
      "        onQiClearPreview = { show ->\n"
      "            if (show) {\n"
      "                popup.listener.onPopupAction(\n"
      "                    PopupAction.PreviewAction(id, com.osfans.trime.qi.QiClear.PREVIEW_LABEL, bounds),\n"
      "                )\n"
      "            } else {\n"
      "                dismissPopupPreview()\n"
      "            }\n"
      "        }\n"
      "        onQiClear = { com.osfans.trime.qi.QiClear.clear(service) }\n")
# 上游连发结束松手时会再派发一次 LONG_CLICK，被这里当成 CLICK 多删一个字；只认连发本身的 CLICK
patch(KV,
      "                } else if (isRepeatable) {\n"
      "                    key.getAction(KeyBehavior.CLICK)?.let { processKeyAction(it, KeyBehavior.CLICK) }\n",
      "                } else if (isRepeatable && behavior == KeyBehavior.CLICK) {\n"
      "                    key.getAction(KeyBehavior.CLICK)?.let { processKeyAction(it, KeyBehavior.CLICK) }\n")
# 「清空」等双字预览加宽到 64dp，不缩字也不裁切（单字预览仍用主题 popup_width）
PD = "app/src/main/java/com/osfans/trime/ime/popup/PopupDelegate.kt"
patch(PD,
      "            lastShowTime = System.currentTimeMillis()\n            setText(content)\n            return\n",
      "            lastShowTime = System.currentTimeMillis()\n            setText(content)\n"
      "            qiResize(this, content, bounds)\n            return\n")
patch(PD, "        placePopup(popup, bounds)\n", "        placePopup(popup, bounds, content)\n")
patch(PD,
      "    private fun placePopup(ui: PopupEntryUi, bounds: Rect) {\n",
      "    private fun qiPopupWidth(content: String): Int =\n"
      "        if (content.length > 1 && !content.startsWith(\"ic@\")) maxOf(popupWidth, context.dp(64)) else popupWidth\n\n"
      "    private fun qiPopupLeft(bounds: Rect, w: Int): Int =\n"
      "        ((bounds.left + bounds.right - w) / 2 - rootBounds.left).coerceIn(0, maxOf(0, rootBounds.width() - w))\n\n"
      "    private fun qiResize(ui: PopupEntryUi, content: String, bounds: Rect) {\n"
      "        val lp = ui.root.layoutParams as? android.widget.FrameLayout.LayoutParams ?: return\n"
      "        val w = qiPopupWidth(content)\n"
      "        if (lp.width == w) return\n"
      "        lp.width = w\n"
      "        lp.leftMargin = qiPopupLeft(bounds, w)\n"
      "        ui.root.layoutParams = lp\n"
      "    }\n\n"
      "    private fun placePopup(ui: PopupEntryUi, bounds: Rect, content: String) {\n")
patch(PD,
      "                lParams(popupWidth, popupHeight) {\n"
      "                    // align popup bottom with key border bottom\n"
      "                    topMargin = maxOf(rootBounds.top, bounds.bottom - popupHeight - popupBottomMargin) - rootBounds.top\n"
      "                    leftMargin = (bounds.left + bounds.right - popupWidth) / 2 - rootBounds.left\n"
      "                },\n",
      "                lParams(qiPopupWidth(content), popupHeight) {\n"
      "                    // align popup bottom with key border bottom\n"
      "                    topMargin = maxOf(rootBounds.top, bounds.bottom - popupHeight - popupBottomMargin) - rootBounds.top\n"
      "                    leftMargin = if (qiPopupWidth(content) == popupWidth) {\n"
      "                        (bounds.left + bounds.right - popupWidth) / 2 - rootBounds.left\n"
      "                    } else {\n"
      "                        qiPopupLeft(bounds, qiPopupWidth(content))\n"
      "                    }\n"
      "                },\n")
# 撤回快照的生命周期：自身清空的 onUpdateSelection 回声由 QiClear 的事务标记识别；切框 / 收键盘 / 任何按键动作销毁
patch(IMS, "        super.onUpdateSelection(\n",
      "        com.osfans.trime.qi.QiClear.onUpdateSelection(newSelStart, newSelEnd, candidatesStart, candidatesEnd)\n"
      "        super.onUpdateSelection(\n")
patch(IMS,
      "        Timber.d(\"onStartInput: restarting=$restarting\")\n",
      "        Timber.d(\"onStartInput: restarting=$restarting\")\n"
      "        com.osfans.trime.qi.QiClear.discard()\n")
patch(IMS,
      "        com.osfans.trime.qi.QiDict.setKeyboardVisible(false)\n        decorLocationUpdated = false\n",
      "        com.osfans.trime.qi.QiDict.setKeyboardVisible(false)\n"
      "        com.osfans.trime.qi.QiClear.discard()\n"
      "        decorLocationUpdated = false\n")
patch("app/src/main/java/com/osfans/trime/ime/keyboard/CommonKeyboardActionListener.kt",
      "            override fun onAction(action: KeyAction) {\n",
      "            override fun onAction(action: KeyAction) {\n"
      "                com.osfans.trime.qi.QiClear.discard()\n")
# 候选栏「撤回」胶囊复用剪贴板气泡：显示优先级 组合候选（barStateMachine）> 撤回 > 剪贴板建议 > 工具栏；
# 撤回期间新剪贴板只更新缓存文字，不抢占；撤回消失后按原 100 秒规则恢复剪贴板气泡
patch("app/src/main/java/com/osfans/trime/ime/bar/ui/ClipboardSuggestionUi.kt",
      "    private val icon =\n", "    val icon =\n")
IBD = "app/src/main/java/com/osfans/trime/ime/bar/InputBarDelegate.kt"
patch(IBD,
      "    private var qiShownClipTime = 0L\n",
      "    private var qiShownClipTime = 0L\n"
      "    private var qiClipText: CharSequence = \"\"\n"
      "    private var qiUndoShown = false\n"
      "    private var qiClipIcon: android.graphics.drawable.Drawable? = null\n")
patch(IBD,
      "                alwaysUi.clipboardUi.text.text = it.text.take(42)\n                qiShownClipTime = it.time\n",
      "                qiClipText = it.text.take(42)\n"
      "                if (!com.osfans.trime.qi.QiClear.undoActive) alwaysUi.clipboardUi.text.text = qiClipText\n"
      "                qiShownClipTime = it.time\n")
patch(IBD,
      "    private fun evalAlwaysUiState() {\n"
      "        val newState =\n"
      "            when {\n"
      "                isClipboardFresh -> AlwaysUi.State.Clipboard\n",
      "    private fun qiApplyUndoPill() {\n"
      "        val undo = com.osfans.trime.qi.QiClear.undoActive\n"
      "        if (undo == qiUndoShown) return\n"
      "        qiUndoShown = undo\n"
      "        val ui = alwaysUi.clipboardUi\n"
      "        if (undo) {\n"
      "            if (qiClipIcon == null) qiClipIcon = ui.icon.drawable\n"
      "            ui.icon.setImageDrawable(com.osfans.trime.qi.QiClear.UndoDrawable(scope.color(\"accent_back\")))\n"
      "            ui.text.text = \"撤回\"\n"
      "            ui.suggestionView.contentDescription = \"撤回清空\"\n"
      "        } else {\n"
      "            qiClipIcon?.let { ui.icon.setImageDrawable(it) }\n"
      "            ui.text.text = qiClipText\n"
      "            ui.suggestionView.contentDescription = null\n"
      "        }\n"
      "    }\n\n"
      "    private fun evalAlwaysUiState() {\n"
      "        qiApplyUndoPill()\n"
      "        val newState =\n"
      "            when {\n"
      "                com.osfans.trime.qi.QiClear.undoActive -> AlwaysUi.State.Clipboard\n"
      "                isClipboardFresh -> AlwaysUi.State.Clipboard\n")
patch(IBD,
      "                setOnClickListener {\n"
      "                    val content = ClipboardHelper.lastBean?.text\n",
      "                setOnClickListener {\n"
      "                    if (com.osfans.trime.qi.QiClear.undoActive) {\n"
      "                        com.osfans.trime.qi.QiClear.undo(service)\n"
      "                        return@setOnClickListener\n"
      "                    }\n"
      "                    val content = ClipboardHelper.lastBean?.text\n")
patch(IBD,
      "                setOnLongClickListener {\n"
      "                    ClipboardHelper.lastBean?.let {\n",
      "                setOnLongClickListener {\n"
      "                    if (com.osfans.trime.qi.QiClear.undoActive) return@setOnLongClickListener true\n"
      "                    ClipboardHelper.lastBean?.let {\n")
patch(IBD,
      "            clipboardUi.dismiss.setOnClickListener {\n"
      "                dismissClipboardSuggestion()\n"
      "            }\n",
      "            clipboardUi.dismiss.setOnClickListener {\n"
      "                if (com.osfans.trime.qi.QiClear.undoActive) {\n"
      "                    com.osfans.trime.qi.QiClear.discard()\n"
      "                } else {\n"
      "                    dismissClipboardSuggestion()\n"
      "                }\n"
      "            }\n")
patch(IBD,
      "            ClipboardHelper.addOnUpdateListener(onClipboardUpdateListener)\n",
      "            ClipboardHelper.addOnUpdateListener(onClipboardUpdateListener)\n"
      "            com.osfans.trime.qi.QiClear.onChange = { evalAlwaysUiState() }\n")

# F14, C6: 静默上游「Rime Daemon / 部署中 / Deploy finish」系统通知。词库同步与杀进程恢复都会触发 Rime 部署，
# 普通用户不应看到 Rime 术语横幅，「无感同步」也不该打扰；部署结果只记日志。
# ensureChannel 改为删除「Rime Daemon」通知渠道：新装不再出现该渠道，旧版遗留的也在下次部署时清掉。
NT = "app/src/main/java/com/osfans/trime/util/Notifications.kt"
patch(NT,
      "    fun ensureChannel() {\n        createNotificationChannel(CHANNEL_ID, appContext.getString(R.string.rime_daemon))\n    }\n",
      "    fun ensureChannel() {\n"
      "        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) notificationManager.deleteNotificationChannel(CHANNEL_ID)\n"
      "    }\n")
patch(NT, "            .let { notificationManager.notify(MESSAGE_ID, it) }\n",
      "            .let { timber.log.Timber.i(\"YiQi: 静默部署通知：%s\", it.extras.getCharSequence(NotificationCompat.EXTRA_TEXT)) }\n",
      count=3)
patch(NT, "            .let { notificationManager.notify(EXTERNAL_SYNC_FALLBACK_MESSAGE_ID, it) }\n",
      "            .let { timber.log.Timber.w(\"YiQi: 静默外部目录授权通知：%s\", it.extras.getCharSequence(NotificationCompat.EXTRA_TEXT)) }\n")
patch("app/src/main/java/com/osfans/trime/daemon/RimeDaemon.kt",
      "        builder.build().let { notificationManager.notify(id, it) }\n",
      "        builder.build().let { Timber.i(\"YiQi: 静默守护进程通知 #%d：%s\", id, it.extras.getCharSequence(NotificationCompat.EXTRA_TEXT)) }\n")

# F20：人工切页（123 / 九宫格数字 / 符号 / 返回 / 符号页中英互切，都走 Eisu_toggle）继承当前 Rime 中 / 英，
# 不再用目标页 YAML 里写死的 ascii_mode 覆写：英文态点 123 → 返回不会被切回中文，中文态进九宫格也不会被切成英文。
# 自动切页（onStartInput 的密码 / 邮箱 / 数字框、方案切换回主键盘）仍按原逻辑初始化语言。
# 「符号」键（select: .qi_symbols）按主键盘当前中 / 英进入中文符号页 symbols 或英文符号页 symbols_en；
# 两套符号页底行「中/英」只在两页之间互切，同样不改 ascii_mode，返回主键盘时中 / 英保持进入前的状态。
patch(KB + "CommonKeyboardActionListener.kt",
      "                        KeyEvent.KEYCODE_EISU -> keyboardWindow.switchKeyboard(action.select)\n",
      "                        KeyEvent.KEYCODE_EISU -> keyboardWindow.switchKeyboard(\n"
      "                            if (action.select == \".qi_symbols\") {\n"
      "                                if (rime.run { statusCached }.isAsciiMode) \"symbols_en\" else \"symbols\"\n"
      "                            } else {\n"
      "                                action.select\n"
      "                            },\n"
      "                            qiInheritAscii = true,\n"
      "                        )\n")
patch(KB + "KeyboardWindow.kt",
      "    private fun attachKeyboard(target: String) {\n",
      "    private fun attachKeyboard(target: String, qiInheritAscii: Boolean = false) {\n")
patch(KB + "KeyboardWindow.kt",
      "            if (currentMode != targetMode) {\n"
      "                service.postRimeJob {\n"
      "                    commitComposition()\n",
      "            if (!qiInheritAscii && currentMode != targetMode) {\n"
      "                service.postRimeJob {\n"
      "                    commitComposition()\n")
patch(KB + "KeyboardWindow.kt",
      "    fun switchKeyboard(to: String) {\n",
      "    fun switchKeyboard(to: String, qiInheritAscii: Boolean = false) {\n")
patch(KB + "KeyboardWindow.kt",
      "            detachCurrentView()\n"
      "            attachKeyboard(target)\n"
      "        }\n"
      "        Timber.d(\"Switched to keyboard: $target\")\n",
      "            detachCurrentView()\n"
      "            attachKeyboard(target, qiInheritAscii)\n"
      "        }\n"
      "        Timber.d(\"Switched to keyboard: $target\")\n")

# F20-fix（QA key-matrix）：主题里 ascii 写成显式 {commit, label} 的键（底行逗号、123 页 ？！），
# 中文态仍显示键级 label（逗号「，」、123 页「?」「!」，同 design/mobile-keyboard.json 与 iOS）；
# 英文态由 ascii 动作直接上屏半角字符，键帽取其 label，单次 Shift / 锁定大写也不会被映射成「<」。
patch(KB + "Key.kt",
      "            keyAction == click &&\n"
      "            !keyActions.containsKey(KeyBehavior.ASCII) &&\n",
      "            keyAction == click &&\n"
      "            (!keyActions.containsKey(KeyBehavior.ASCII) || keyActions[KeyBehavior.ASCII]?.commit?.isNotEmpty() == true) &&\n")
# 英文态空格键显示「英文」，中文态显示当前方案名（同 iOS KeyboardView.refresh 的 .space 分支）
patch(KB + "KeyAction.kt",
      "    private fun getSpaceKeySchemaName(): String = rime.run {\n",
      "    private fun getSpaceKeySchemaName(): String = rime.run {\n"
      "        if (statusCached.isAsciiMode) return@run \"英文\"\n")

# F21：Rime 就绪、主题载入后，用候选栏同款 Typeface 在后台探测本机缺字形，
# 写出 qi_local/qi_missing_glyphs.{txt,ver} 供 qi_glyph_filter.lua 过滤方框候选。
patch(IMS,
      "                ContextCompat.getMainExecutor(this@TrimeInputMethodService).execute { qiAttachDeferredInputView() }\n",
      "                ContextCompat.getMainExecutor(this@TrimeInputMethodService).execute { qiAttachDeferredInputView() }\n"
      "                com.osfans.trime.qi.QiGlyphProbe.start(ThemeManager.activeTheme.fonts.candidate)\n")

# F23（design/mobile-keyboard.json，对标微信输入法 4.0.2，与 iOS 1:1）：
# 1. 英文态专用上滑 qi_ascii_swipe_up：主键盘标点键中文「，」上滑「。」、英文「.」上滑「,」（含单次 Shift / 大写锁定）
patch("app/src/main/java/com/osfans/trime/data/theme/model/TextKeyboard.kt",
      "        val ascii: KeyActionToken? = null,\n",
      "        val ascii: KeyActionToken? = null,\n"
      "        val qiAsciiSwipeUp: KeyActionToken? = null,\n")
patch(KB + "Key.kt",
      "    var edgeFlags = 0\n",
      "    /** 一炁 F23：英文态专用上滑（qi_ascii_swipe_up），中文态仍用 swipe_up */\n"
      "    private val qiAsciiSwipeUp: KeyAction? = keyDef?.qiAsciiSwipeUp.orAbsent?.let { theme.resolveAction(it) }\n\n"
      "    var edgeFlags = 0\n")
patch(KB + "Key.kt",
      "    fun getAction(behavior: KeyBehavior): KeyAction? = keyActions[behavior]",
      "    fun getAction(behavior: KeyBehavior): KeyAction? = qiAsciiSwipeUp?.takeIf { behavior == KeyBehavior.SWIPE_UP && qiIsAsciiMode() }\n"
      "        ?: keyActions[behavior]")
patch(KB + "Key.kt",
      "(longClick ?: keyActions[KeyBehavior.SWIPE_UP])?.getLabel(parent)",
      "(qiAsciiSwipeUp?.takeIf { qiIsAsciiMode() } ?: longClick ?: keyActions[KeyBehavior.SWIPE_UP])?.getLabel(parent)")
# 2. 回车键处于发送 / 搜索 / 前往（IME_ACTION_SEND / SEARCH / GO）时品牌绿底白字，按下态加深（accent_hilited_back）
patch("app/src/main/java/com/osfans/trime/ime/broadcast/EnterKeyDisplayDelegate.kt",
      "        const val DEFAULT_LABEL = \"Enter\"\n",
      "        const val DEFAULT_LABEL = \"Enter\"\n\n"
      "        /** 一炁 F23：回车键当前是发送 / 搜索 / 前往等主要提交动作（键帽改用品牌绿强调色） */\n"
      "        @Volatile\n"
      "        var qiPrimary = false\n"
      "            private set\n")
patch("app/src/main/java/com/osfans/trime/ime/broadcast/EnterKeyDisplayDelegate.kt",
      "        val action = EditorEnterAction.resolve(inputType, imeOptions, actionId, actionLabel)\n",
      "        val action = EditorEnterAction.resolve(inputType, imeOptions, actionId, actionLabel)\n"
      "        val qiWasPrimary = qiPrimary\n"
      "        qiPrimary = action == EditorInfo.IME_ACTION_SEND || action == EditorInfo.IME_ACTION_SEARCH || action == EditorInfo.IME_ACTION_GO\n")
patch("app/src/main/java/com/osfans/trime/ime/broadcast/EnterKeyDisplayDelegate.kt",
      "        if (keyLabel == label) return\n",
      "        if (keyLabel == label && qiWasPrimary == qiPrimary) return\n")
patch(KB + "Key.kt",
      "    init {\n        if (keyDef != null) {\n",
      "    // 一炁 F23：发送 / 搜索 / 前往态的回车键用 design/tokens.json 品牌绿（accent_back），按下 accent_hilited_back\n"
      "    private val qiAccentReturn: Boolean\n"
      "        get() = click?.code == KeyEvent.KEYCODE_ENTER && com.osfans.trime.ime.broadcast.EnterKeyDisplayDelegate.qiPrimary\n"
      "    private val qiAccentBack by schemeColor { runCatching { ColorManager.getDrawable(\"accent_back\") }.getOrNull() ?: keyBackground }\n"
      "    private val qiAccentHlBack by schemeColor { runCatching { ColorManager.getDrawable(\"accent_hilited_back\") }.getOrNull() ?: qiAccentBack }\n"
      "    private val qiAccentText by schemeColor { getColor(\"accent_text\", android.graphics.Color.WHITE) }\n\n"
      "    init {\n        if (keyDef != null) {\n")
patch(KB + "Key.kt",
      "    fun getBackgroundDrawable(): Drawable? = when (appearanceType) {\n",
      "    fun getBackgroundDrawable(): Drawable? = if (qiAccentReturn) {\n"
      "        if (isPressed) qiAccentHlBack else qiAccentBack\n"
      "    } else when (appearanceType) {\n")
patch(KB + "Key.kt",
      "    fun getTextColor(): Int = when (appearanceType) {\n",
      "    fun getTextColor(): Int = if (qiAccentReturn) qiAccentText else when (appearanceType) {\n")
# 逗号 / 句号长按气泡最左的「换行」：提交真正的换行符 U+000A（组合中先上屏候选），绝不上屏汉字「换行」
patch(KB + "KeyView.kt",
      "theme.resolveAction(com.osfans.trime.data.theme.model.KeyActionToken.Inline(commit = action)),",
      "theme.resolveAction(com.osfans.trime.data.theme.model.KeyActionToken.Inline(commit = if (action == \"换行\") \"\\n\" else action)),")
# 气泡里的双字项（换行）用 16sp（F25：配合 1.65× 加宽格），单行完整显示（单字仍 popup_text_size）。
# 注意 view(::AutoScaleTextView) { } 的接收者是 TextView，裸写 text 会取到 TextView 自己（此时为空）的文字，
# 必须用 this@PopupKeyUi.text 取气泡项标签（F23-fix：QA 实测此前「换行」按 22sp 绘制只露出「换」）
patch(POP + "PopupKeyboardUi.kt",
      "            textSize = theme.style.popupTextSize\n",
      "            textSize = this@PopupKeyUi.text.let { label ->\n"
      "                if (label.length > 1 && !label.startsWith(\"ic@\") && label.any { Character.isIdeographic(it.code) }) {\n"
      "                    minOf(theme.style.popupTextSize, 16f)\n"
      "                } else {\n"
      "                    theme.style.popupTextSize\n"
      "                }\n"
      "            }\n")
# F23-fix-2 真根因：上游 keyUis 把非单个 ASCII 的气泡项先 resolveAction(label).getLabel()，再只取首个码位
# （String(Character.toChars(it.codePointAt(0)))），「换行」进 PopupKeyUi 前就被截成「换」，长度 1 也就不缩字号。
# 含 CJK 表意字的多字标签（换行）整串保留；单字 / 图标 / 其他多字预设仍按上游取首字。上屏值取 keys（"换行"→"\n"），不受影响。
patch(POP + "PopupKeyboardUi.kt",
      "                        it.isNotEmpty() -> String(Character.toChars(it.codePointAt(0)))\n",
      "                        it.codePointCount(0, it.length) > 1 && it.any { c -> Character.isIdeographic(c.code) } -> it\n"
      "                        it.isNotEmpty() -> String(Character.toChars(it.codePointAt(0)))\n")
# F25：长按气泡里含汉字的多字项（「换行」）格宽加到 popup_width 的 1.65 倍，与相邻格之间留 6dp 间隙并在中线画竖向细分隔线
# （1dp 宽、格高 54%、浅 #E0E3E8 / 深 #45454A，按气泡底色亮度选），对标微信 w-hold；
# 默认项（索引 1）中心仍对准被按键中心，再左右夹回屏内；命中按每格真实区间判定（两格之间含间隙以中线为界），不再 floor(x / keyWidth)
patch(POP + "PopupKeyboardUi.kt",
      "    override val offsetX = (((triggerBounds.width() - keyWidth) / 2) - (keyWidth * focusColumn)).let { ox ->\n"
      "        val w = keyWidth * columnCount\n",
      "    private fun qiIsWide(label: String) =\n"
      "        !label.startsWith(\"ic@\") && label.codePointCount(0, label.length) > 1 && label.any { Character.isIdeographic(it.code) }\n"
      "    private val qiColW = IntArray(columnCount) { if (columnCount > 1 && qiIsWide(labels[it])) (keyWidth * 1.65f).roundToInt() else keyWidth }\n"
      "    private val qiGapW = ctx.dp(6)\n"
      "    // qiHasGap[i]：第 i 格左侧有分隔间隙（加宽格与任一邻格之间）\n"
      "    private val qiHasGap = BooleanArray(columnCount) { it > 0 && (qiColW[it] != keyWidth || qiColW[it - 1] != keyWidth) }\n"
      "    private val qiColX = IntArray(columnCount).also { xs ->\n"
      "        var acc = 0\n"
      "        for (i in 0 until columnCount) {\n"
      "            if (qiHasGap[i]) acc += qiGapW\n"
      "            xs[i] = acc\n"
      "            acc += qiColW[i]\n"
      "        }\n"
      "    }\n"
      "    private val qiTotalW = if (columnCount == 0) 0 else qiColX[columnCount - 1] + qiColW[columnCount - 1]\n"
      "    private var qiDividerColor = qiDividerColorFor()\n"
      "    private val qiDividerPaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)\n"
      "\n"
      "    private fun qiDividerColorFor(): Int {\n"
      "        val c = scope.colors.popupBackColor\n"
      "        val luma = 0.299 * android.graphics.Color.red(c) + 0.587 * android.graphics.Color.green(c) + 0.114 * android.graphics.Color.blue(c)\n"
      "        return if (luma < 128) 0xFF45454A.toInt() else 0xFFE0E3E8.toInt()\n"
      "    }\n"
      "\n"
      "    private inner class QiDividerView : android.view.View(ctx) {\n"
      "        override fun onDraw(canvas: android.graphics.Canvas) {\n"
      "            val lw = ctx.dp(1).toFloat()\n"
      "            val h = height * 0.54f\n"
      "            val cx = width / 2f\n"
      "            val top = (height - h) / 2f\n"
      "            qiDividerPaint.color = qiDividerColor\n"
      "            canvas.drawRect(cx - lw / 2f, top, cx + lw / 2f, top + h, qiDividerPaint)\n"
      "        }\n"
      "    }\n"
      "\n"
      "    private val qiDividers = (0 until columnCount).filter { qiHasGap[it] }.associateWith { QiDividerView() }\n"
      "\n"
      "    private fun qiColumnAt(x: Float): Int {\n"
      "        for (i in 0 until columnCount - 1) {\n"
      "            val boundary = (qiColX[i] + qiColW[i] + qiColX[i + 1]) / 2f\n"
      "            if (x < boundary) return i\n"
      "        }\n"
      "        return (columnCount - 1).coerceAtLeast(0)\n"
      "    }\n"
      "\n"
      "    override val offsetX = ((triggerBounds.width() / 2) - (qiColX[focusColumn] + qiColW[focusColumn] / 2)).let { ox ->\n"
      "        val w = qiTotalW\n")
patch(POP + "PopupKeyboardUi.kt",
      "            else -> limitIndex(floor(x / keyWidth).toInt(), columnCount)\n",
      "            else -> qiColumnAt(x)\n")
patch(POP + "PopupKeyboardUi.kt",
      "                            add(keyUi.root, lParams(keyWidth, keyHeight))\n",
      "                            qiDividers[j]?.let { add(it, lParams(qiGapW, keyHeight)) }\n"
      "                            add(keyUi.root, lParams(qiColW[j], keyHeight))\n")
patch(POP + "PopupKeyboardUi.kt",
      "        focusBackground.setColor(scope.colors.hilitedPopupBackColor)\n        keyUis.forEachIndexed",
      "        focusBackground.setColor(scope.colors.hilitedPopupBackColor)\n"
      "        qiDividerColor = qiDividerColorFor()\n"
      "        qiDividers.values.forEach { it.invalidate() }\n"
      "        keyUis.forEachIndexed")
# 3. 九宫格左栏 qi_left_stack：上三行左列的按键（@ % - +）按顺序把上三行总高等分，键间保留 vertical_gap
patch("app/src/main/java/com/osfans/trime/data/theme/model/TextKeyboard.kt",
      "    val asciiKeyboard: String = \"\",\n",
      "    val asciiKeyboard: String = \"\",\n"
      "    val qiLeftStack: Boolean = false,\n")
patch(KB + "Keyboard.kt",
      "            mKeys.forEachIndexed { index, key ->\n",
      "            // 一炁 F23：左列纵向等分（九宫格 @ % - +）：首键所在列、末行以上的键按出现顺序平分该列总高\n"
      "            if (selfConfig.qiLeftStack && mKeys.isNotEmpty()) {\n"
      "                val first = mKeys[0]\n"
      "                val colRight = first.x + first.width\n"
      "                val lastRow = mKeys.maxOf { it.row }\n"
      "                val stack = mKeys.filter { it.row < lastRow && it.x < colRight }\n"
      "                if (stack.size > 1) {\n"
      "                    val top = stack.minOf { it.y }\n"
      "                    val span = stack.maxOf { it.y + it.height } - top\n"
      "                    stack.forEachIndexed { i, k ->\n"
      "                        val y0 = top + span * i / stack.size\n"
      "                        k.x = first.x\n"
      "                        k.width = first.width\n"
      "                        k.y = y0\n"
      "                        k.height = top + span * (i + 1) / stack.size - y0\n"
      "                        k.column = 0\n"
      "                    }\n"
      "                }\n"
      "            }\n\n"
      "            mKeys.forEachIndexed { index, key ->\n")
# 5. 123 / 全符号页「换行」（Qi_newline，select: .default）：先换行，再自动回主键盘，继承当前中英（不重置 ascii_mode）
patch(KB + "CommonKeyboardActionListener.kt",
      "                            service.commitText(qiText)\n"
      "                        }\n"
      "                        false\n"
      "                    }\n",
      "                            service.commitText(qiText)\n"
      "                        }\n"
      "                        if (action.select.isNotEmpty()) keyboardWindow.switchKeyboard(action.select, qiInheritAscii = true)\n"
      "                        false\n"
      "                    }\n")

# F26：按键触感 3 档（关闭 / 轻柔 / 标准，默认轻柔，见 qi/QiHaptics.kt），与 iOS 主 App「按键触感」1:1。
# 所有震动入口（按下、长按、退格「清空」预览、候选长按）统一经 keyPressVibrate 交给 QiHaptics 按档位与波形处理；
# 按下震动跟随档位（关闭时 QiHaptics 直接返回），抬手 / 连发震动固定不开（不再读 Trime 的三个开关，避免默认全关或遗留开启）
patch(KB + "InputFeedbackManager.kt",
      "        if (!vibrateOnKeyPress) return\n"
      "        val duration: Long = vibrationDuration.toLong()\n"
      "        val hfc =\n"
      "            if (longPress) {\n"
      "                HapticFeedbackConstants.LONG_PRESS\n"
      "            } else {\n"
      "                HapticFeedbackConstants.KEYBOARD_TAP\n"
      "            }\n"
      "\n"
      "        if (duration != 0L) { // use vibrator\n"
      "            if (hasAmplitudeControl && vibrationAmplitude != 0) {\n"
      "                vibrator.vibrate(VibrationEffect.createOneShot(duration, vibrationAmplitude))\n"
      "            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {\n"
      "                val ve = VibrationEffect.createOneShot(duration, VibrationEffect.DEFAULT_AMPLITUDE)\n"
      "                vibrator.vibrate(ve)\n"
      "            } else {\n"
      "                @Suppress(\"DEPRECATION\")\n"
      "                vibrator.vibrate(duration)\n"
      "            }\n"
      "        } else {\n"
      "            @Suppress(\"DEPRECATION\")\n"
      "            val flags =\n"
      "                HapticFeedbackConstants.FLAG_IGNORE_VIEW_SETTING or HapticFeedbackConstants.FLAG_IGNORE_GLOBAL_SETTING\n"
      "            view.performHapticFeedback(hfc, flags)\n"
      "        }\n"
      "    }\n",
      "        com.osfans.trime.qi.QiHaptics.keyPress(view, longPress)\n"
      "    }\n")
patch(KB + "InputFeedbackManager.kt",
      "    private val hasAmplitudeControl =\n"
      "        (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) &&\n"
      "            vibrator.hasAmplitudeControl()\n"
      "\n"
      "    private val vibrateOnKeyPress by keyboardPrefs.vibrateOnKeyPress\n"
      "    private val vibrationDuration by keyboardPrefs.vibrationDuration\n"
      "    private val vibrationAmplitude by keyboardPrefs.vibrationAmplitude\n"
      "\n",
      "")
patch(KB + "GestureFrame.kt",
      "        private val vibrateOnKeyPress by AppPrefs.defaultInstance().keyboard.vibrateOnKeyPress\n"
      "        private val vibrateOnKeyRelease by AppPrefs.defaultInstance().keyboard.vibrateOnKeyRelease\n"
      "        private val vibrateOnKeyRepeat by AppPrefs.defaultInstance().keyboard.vibrateOnKeyRepeat\n",
      "        // F26：按下震动交给 QiHaptics 按「按键触感」档位决定（关闭时静默）；抬手 / 连发震动不开\n"
      "        private val vibrateOnKeyPress = true\n"
      "        private val vibrateOnKeyRelease = false\n"
      "        private val vibrateOnKeyRepeat = false\n")

# C6: 界面中统一称「一炁输入法」
for rel, pairs in {
    "app/src/main/res/values-zh-rCN/strings.xml": [
        ("同文输入法", "一炁输入法"),
        ("同文", "一炁"),
        ("击响中文之韵", "小鹤双拼 · 全拼 · 跨端同步"),
    ],
    "app/src/main/res/values-zh-rTW/strings.xml": [
        ("同文輸入法", "一炁輸入法"),
        ("同文", "一炁"),
        ("擊響中文之韻", "小鶴雙拼 · 全拼 · 跨端同步"),
    ],
    "app/src/main/res/values/strings.xml": [
        ("Trime", "YiQi"),
        ("Rimes with Your Keystrokes on Android", "小鹤双拼 · 全拼 · 跨端同步"),
    ],
}.items():
    p = T / rel
    s = p.read_text()
    for a, b in pairs:
        s = s.replace(a, b)
    p.write_text(s)
