// The vendored UMD libraries, loaded as modules; each sets its global.
import "vendor/marked.js";
import "vendor/purify.js";

export const marked = globalThis.marked;
export const DOMPurify = globalThis.DOMPurify;
