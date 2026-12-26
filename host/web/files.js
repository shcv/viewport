// Files in a browser. Where the page may write to files, they keep their
// place, and saving again replaces them. Elsewhere saving is a download.
const handles = new Map();
let next = 1;
const android = new Map();
// Called by host/android/App.java.
globalThis.viewportSaved = (id, name, problem) => {
  android.get(id)?.(problem ? { problem } : name ? { place: name } : { canceled: true });
  android.delete(id);
};

const keep = handle => {
  const place = `browser:${next++}/${handle.name}`;
  handles.set(place, handle);
  return place;
};
const canceled = e => e?.name === "AbortError";

function pick(r) {
  return new Promise(done => {
    const input = document.createElement("input");
    input.type = "file";
    input.multiple = r.many;
    // An Android phone knows few extensions, and would hide the files.
    if (!globalThis.ViewportAndroid) input.accept = r.kinds.flatMap(k => k.extensions.map(e => "." + e)).join();
    input.style.display = "none";
    const finish = files => { input.remove(); done(files); };
    input.onchange = () => finish([...input.files].map(file => ({ file, place: file.name })));
    input.oncancel = () => finish([]);
    document.body.append(input); // Some browsers forget it otherwise.
    input.click();
  });
}

const types = r => r.kinds.map(k => ({ description: k.name, accept: { "application/octet-stream": k.extensions.map(e => "." + e) } }));

async function open(r) {
  if (globalThis.showOpenFilePicker) {
    try {
      const chosen = await showOpenFilePicker({ multiple: r.many, types: types(r) });
      return await Promise.all(chosen.map(async h => ({ file: await h.getFile(), place: keep(h) })));
    } catch (e) {
      if (canceled(e)) return [];
      // Not in this frame, or not with these extensions.
      if (e.name !== "SecurityError" && e.name !== "TypeError") throw e;
    }
  }
  return pick(r);
}

async function save(r, data) {
  let handle = r.ask ? null : handles.get(r.place);
  const name = r.name || r.place.slice(r.place.lastIndexOf("/") + 1) || "Untitled";
  if (!handle && globalThis.showSaveFilePicker) {
    try {
      handle = await showSaveFilePicker({ suggestedName: name, types: types(r) });
    } catch (e) {
      if (canceled(e)) return { canceled: true };
      if (e.name !== "SecurityError" && e.name !== "TypeError") throw e;
    }
  }
  if (handle) {
    const out = await handle.createWritable();
    try { await out.write(data); await out.close(); }
    catch (e) { await out.abort().catch(() => {}); throw e; }
    return { place: handles.get(r.place) === handle ? r.place : keep(handle) };
  }
  const blob = new Blob([data], { type: "application/octet-stream" });
  if (globalThis.ViewportAndroid) {
    const text = await new Promise((done, fail) => {
      const reader = new FileReader();
      reader.onload = () => done(reader.result.slice(reader.result.indexOf(",") + 1));
      reader.onerror = () => fail(reader.error);
      reader.readAsDataURL(blob);
    });
    return new Promise(done => {
      const id = next++;
      android.set(id, done);
      ViewportAndroid.save(id, name, text);
    });
  }
  const link = document.createElement("a");
  link.href = URL.createObjectURL(blob);
  link.download = name;
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 60000);
  return { place: name };
}

/** Do what one request says, and call answer(status, more, text, bytes). */
export async function run(r, data, answer) {
  const none = new Uint8Array();
  try {
    if (r.what === "save") {
      const { place, problem, canceled } = await save(r, data);
      if (problem) answer(2, 0, problem, none);
      else if (canceled) answer(1, 0, "", none);
      else answer(0, 0, place, none);
    } else if (r.what === "open") {
      const files = await open(r);
      if (!files.length) return answer(1, 0, "", none);
      // All are read first, so that a problem is the only answer.
      const read = await Promise.all(files.map(async f => new Uint8Array(await f.file.arrayBuffer())));
      files.forEach((f, i) => answer(0, Number(i + 1 < files.length), f.place, read[i]));
    }
  } catch (e) { answer(2, 0, e?.message || String(e), none); }
}
