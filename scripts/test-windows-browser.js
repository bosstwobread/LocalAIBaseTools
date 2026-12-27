"use strict";

// This local, extension-only fixture tests the managed transport and rendered
// controls without opening accounts, injecting site content or emulating a
// YouTube or Netflix sender. Never send material out of Edge as test output.
(async function run() {
  const query = new URLSearchParams(location.search);
  const nonce = query.get("id"), port = query.get("port"), mode = query.get("mode");
  if (chrome.runtime.id !== "ndmbmmhddeibbojclldpaabmkcielfmj" ||
      !/^[a-f0-9]{32}$/.test(nonce) || !/^\d{4,5}$/.test(port) || !["status", "live"].includes(mode)) return;

  // Delay the page load event until the asynchronous assertions are done.
  const gate = document.createElement("img");
  gate.src = "http://127.0.0.1:" + port + "/" + nonce + "/HOLD";
  document.body.append(gate);
  let step = "VIDEO";
  const timer = setTimeout(() => report("FAIL_WAIT_" + step), mode === "live" ? 130000 : 23000);
  function report(name) {
    clearTimeout(timer);
    document.title = "RESULT_" + name;
    document.body.replaceChildren();
    gate.removeAttribute("src");
  }
  function request(data, watch = false) {
    return new Promise((resolve, reject) => {
      const port = onlineSubtitleConnectManaged(watch);
      port.onDisconnect.addListener(() => {
        void chrome.runtime.lastError;
        reject(new Error("Disconnected"));
      });
      port.onMessage.addListener(answer => {
        resolve(answer);
        port.disconnect();
      });
      port.postMessage(data);
    });
  }
  try {
    const element = id => document.getElementById(id);
    const video = document.querySelector("video");
    const track = video.addTextTrack("subtitles", "English", "en");
    track.mode = "hidden";
    track.addCue(new VTTCue(0, 7.99, "The sky is blue."));
    video.muted = true;
    await video.play();
    await new Promise(done => video.addEventListener("timeupdate", done, { once: true }));
    const cue = track.activeCues[0];
    const [{ text }] = onlineSubtitleGroupCaptionSentences(
      [{ start: cue.startTime, end: cue.endTime, text: cue.text }], 1, "en"
    );
    if (video.paused || video.currentTime <= 0 || video.videoWidth !== 320 || text !== "The sky is blue.") throw Error();

    step = "SOURCE";
    const original = element("original"), translated = element("translated");
    const panel = onlineSubtitleCreateInteractions({
      player: element("player"), root: element("root"), stack: element("stack"), original,
      onWord() {}, onDismiss() {}, message: key => key,
    });
    panel.renderSource(text, "en");
    if (original.textContent !== text || !original.querySelector("button")) throw Error();

    step = "STATUS";
    if ((await request({}, true)).enabled !== true) throw Error();
    step = "SETTINGS";
    const settings = await request({ type: "getSettings" });
    if (!settings.ok || settings.targetLanguage !== "zh-CN") throw Error();
    if (mode === "status") return report("PASS_STATUS");

    step = "CAPTIONS";
    const reply = await request({ type: "translate", cues: [{ id: 1, text }] });
    if (!reply.ok || reply.translations[0]?.id !== 1 || !/天/.test(reply.translations[0].text) ||
        !/蓝/.test(reply.translations[0].text)) throw Error();
    translated.textContent = reply.translations[0].text;
    await new Promise(done => video.addEventListener("timeupdate", done, { once: true }));
    if (!translated.offsetHeight || !original.offsetHeight || video.paused) throw Error();

    step = "WORD";
    video.pause();
    panel.showLookup("sky");
    const info = await request({ type: "explainWord", word: "sky", sentence: text });
    if (!info.ok || !/天|空/.test(info.meaning)) throw Error();
    panel.completeLookup({ meaning: info.meaning, targetLanguage: "zh-CN" });
    if (!document.querySelector(".online-subtitle-lookup-result")?.offsetHeight) throw Error();
    panel.destroy();
    report("PASS_VIDEO_CAPTIONS_WORD");
  } catch {
    report("FAIL_" + step);
  }
}());
