// Only in the copy of FileKey 1.13 at v113.filekey.app: the line at the top leads to the current FileKey. If somebody's
// "send me a file" link (/web/#to=...) opened this page, that part of the address goes along.
const current = document.querySelector("#older a");
const address = current.href;
const follow = () => { current.href = address + (new URLSearchParams(location.hash.slice(1)).has("to") ? location.hash : ""); };
follow();
addEventListener("hashchange", follow);
