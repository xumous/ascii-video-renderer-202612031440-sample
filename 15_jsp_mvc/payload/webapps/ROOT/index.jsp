<%-- 徐某 ASCII 视频工坊 · JSP 版首页（MVC 的 View） --%>
<%@ page contentType="text/html; charset=UTF-8" pageEncoding="UTF-8" %>
<%@ include file="header.jsp" %>


<main class="layout">
    <section class="stage">
        <div id="dropzone" class="dropzone">
            <canvas id="screen" width="960" height="540"></canvas>
            <div id="hint" class="hint">
                <strong>把视频或图片拖到这里</strong>
                <span>也可以点击下方“选择文件”，或直接输入本机路径</span>
            </div>
            <div id="uploadBar" class="upload-bar" hidden>
                <div id="uploadFill"></div>
            </div>
        </div>
        <div class="transport">
            <button id="btnPlay" class="primary">▶ 播放</button>
            <button id="btnStop">■ 停止</button>
            <input id="seek" type="range" min="0" max="1000" value="0" step="1"/>
            <span id="time" class="time">00:00 / 00:00</span>
            <label class="vol">音量 <input id="volume" type="range" min="0" max="100" value="80"/></label>
        </div>
        <div class="openrow">
            <input id="pathInput" type="text" placeholder="本机视频路径，例如 D:\video\demo.mp4"/>
            <button id="btnOpenPath">载入路径</button>
            <button id="btnPick">选择文件</button>
            <input id="fileInput" type="file" accept="video/*,image/*" hidden/>
        </div>
        <div class="statusline">
            <span id="status">等待打开文件</span>
            <span id="meta"></span>
        </div>
    </section>

    <aside class="panel">
        <div class="card">
            <h2>字符设置</h2>
            <label class="row"><span>字符列数</span><b id="colsVal">300</b></label>
            <input id="cols" type="range" min="10" max="800" value="300"/>
            <label class="row"><span>刷新帧率</span><b id="fpsVal">24</b></label>
            <input id="fps" type="range" min="1" max="60" value="24"/>
            <label class="check"><input id="fill" type="checkbox" checked/> 填充字符格背景</label>
        </div>

        <div class="card">
            <h2>导出设置</h2>
            <label class="field">编码器
                <select id="encoder">
                    <option value="auto">自动（GPU 优先）</option>
                    <option value="nvenc">NVIDIA NVENC</option>
                    <option value="qsv">Intel QuickSync</option>
                    <option value="amf">AMD AMF</option>
                    <option value="cpu">CPU 软编码</option>
                </select>
            </label>
            <label class="field">质量
                <select id="quality">
                    <option value="0">高质量</option>
                    <option value="1" selected>标准</option>
                    <option value="2">小体积</option>
                </select>
            </label>
            <div class="checks">
                <label class="check"><input id="mkv" type="checkbox"/> MKV</label>
                <label class="check"><input id="hevc" type="checkbox"/> HEVC</label>
                <label class="check"><input id="audio" type="checkbox" checked/> 音频</label>
            </div>
            <button id="btnExport" class="primary wide">导出字符视频</button>
            <div class="progress">
                <div id="exportFill"></div>
            </div>
            <div id="exportMsg" class="small">长视频会自动校验帧数，绝不假报完成</div>
        </div>

        <div class="card">
            <h2>当前画面</h2>
            <button id="btnPng" class="wide">保存 PNG</button>
            <button id="btnTxt" class="wide">保存 TXT</button>
            <p class="small">保存的是当前播放位置的字符画；TXT 使用同一套 48 级梯度。</p>
        </div>
    </aside>
</main>


<audio id="audio" hidden></audio>
<script src="app.js"></script>
<%@ include file="footer.jsp" %>
