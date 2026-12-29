// Puts what words.ts says into the box. The looks are in the page itself (web/web/index.html).
import type { Action, Step } from "./flow.js";
import type { Button, Icon, Screen } from "./words.js";

/** Work that's done sooner than this never shows. The box goes straight to the result. */
const PATIENCE = 200;
/**
 * Saving often takes longer than that, also with a small file, because the browser checks it first. Nothing on the screen is to
 * move when somebody saves, so how far it has got only shows with a big one.
 */
const WHILE_SAVING = 2000;

type Shown = { step: Step; screen: Screen };
const isSaving = (shown: Shown | null) => shown?.step.at === "work" && shown.step.doing === "saving";

type Inside = Node | string | undefined | false;

/** An element with its class, or with all its attributes. What's inside is never read as HTML. */
export function el<K extends keyof HTMLElementTagNameMap>(tag: K, attributes: string | Record<string, string> = "", ...inside: Inside[]): HTMLElementTagNameMap[K] {
  const e = document.createElement(tag);
  for (const [name, value] of Object.entries(typeof attributes === "string" ? { class: attributes } : attributes)) if (value) e.setAttribute(name, value);
  e.append(...inside.filter((i): i is Node | string => !!i));
  return e;
}

function svg(cls: string, viewBox = "", ...shapes: [tag: string, attributes: Record<string, string>][]): SVGElement {
  const make = (tag: string, attributes: Record<string, string>) => {
    const e = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (const [name, value] of Object.entries(attributes)) if (value) e.setAttribute(name, value);
    return e;
  };
  const e = make("svg", { class: cls, viewBox, "aria-hidden": "true" });
  e.append(...shapes.map(([tag, attributes]) => make(tag, attributes)));
  return e;
}

/** One of the icons at the end of the page. */
export const icon = (name: string) => svg(`line-art ${name}`, "0 0 24 24", ["use", { href: `#i-${name}` }]);

/** FileKey's logo, drawn in lines, so that it can fill in and its lock can open. */
const logo = (state = "") => svg(`logo ${state}`, "0 0 22 27",
  ["path", { class: "file", d: "M13.75 1.5446H5.5A4.5833 4.5833 0 0 0 .9167 6.1279V20.7946A4.5833 4.5833 0 0 0 5.5 25.378H16.5A4.5833 4.5833 0 0 0 21.0833 20.7946V8.8779C19.3 5.9 16.75 3.35 13.75 1.5446Z" }],
  ["path", { d: "M13.75 1.5446V4.2945A4.5833 4.5833 0 0 0 18.3333 8.8779H21.0833" }],
  ["path", { class: "shackle", d: "M8.25 15.2945V12.5444A2.75 2.75 0 0 1 13.75 12.5444V14" }],
  ["rect", { x: "6.4167", y: "15.2945", width: "9.1667", height: "6.4167", rx: "1.8333" }],
);

const picture = (name: Icon) =>
  name === "logo" ? logo() : name === "locked" ? logo("full shut") : name === "unlocked" ? logo("full open") : icon(name);

/** What a passkey can be called at most. It's the same in the desktop apps. */
const LONGEST = "40";
/** Password managers put their own menu over a field that asks for a name. These keep it away, one by one. */
const NO_FILLING = { autocomplete: "off", "data-1p-ignore": "true", "data-lpignore": "true", "data-bwignore": "true", "data-form-type": "other" };

const dotted = (facts: string[]) => facts.flatMap((fact, i) => (i ? [" ", el("span", { class: "dot", "aria-hidden": "true" }, "·"), " ", fact] : fact));

/** Hebrew, Arabic and the other scripts that are written from right to left. */
const RIGHT_TO_LEFT = /[\u0590-\u08ff\ufb1d-\ufdff\ufe70-\ufefc\u{10800}-\u{10fff}\u{1e800}-\u{1efff}]/u;
/** Chinese, Japanese, Korean and emoji: they're about as wide as two other letters. */
const WIDE = /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\u{1f000}-\u{1faff}\u{20000}-\u{3fffd}]/u;
/** How much of a name's ending always shows. */
const ENDING = 16;

/**
 * A file's name on a line of its own. If it's too long for that, it loses its middle, because its ending says what kind of
 * file it is. That doesn't go with writing from right to left, so such a name takes as many lines as it needs.
 */
function nameLine({ before = "", name }: { before?: string; name: string }): HTMLElement {
  const letters = "Segmenter" in Intl ? Array.from(new Intl.Segmenter().segment(name), (s) => s.segment) : [...name];
  const line = el("p", "name");
  let cut = letters.length;
  for (let width = 0; cut > 0 && (width += WIDE.test(letters[cut - 1]!) ? 2 : 1) <= ENDING; ) cut--;
  if (RIGHT_TO_LEFT.test(name)) {
    line.classList.add("all");
    line.append(before, el("bdi", "", name));
  } else if (!cut) {
    line.append(before + name);
  } else {
    const [start, end] = [letters.slice(0, cut).join(""), letters.slice(cut).join("")];
    line.append(
      el("span", "sr", before + name),
      el("span", { class: "cut", "aria-hidden": "true" }, before && el("span", "", before), el("span", "head", start), el("span", "tail", end)),
    );
  }
  line.title = name;
  return line;
}

/** Where they type the new passkey's name. */
function nameField({ name, usual }: { name: string; usual: string }, label: string): HTMLElement {
  const field = el("input", { class: "called", placeholder: usual, "aria-label": label, maxlength: LONGEST, enterkeyhint: "go", spellcheck: "false", autocorrect: "off", ...NO_FILLING });
  field.value = name;
  // The first time the cursor gets there, the usual one is selected, so that typing replaces it.
  const select = () => void (field.value === usual && field.setSelectionRange(0, usual.length));
  field.addEventListener("focus", () => (select(), setTimeout(select)), { once: true }); // a tap puts the cursor somewhere in between
  // It's a form, so that Enter, or Go on a phone's keyboard, presses the button. While a word is still being put together, as in
  // Japanese, Enter only ends that.
  return el("form", { novalidate: "novalidate" }, field);
}

function button({ does, label, icon: art, main, href }: Button, looks: string): HTMLElement {
  const cls = main ? `${looks} main` : looks;
  const inside = [art && icon(art), el("span", "", label)];
  // A link opens in a new tab, so that nothing on this page gets lost.
  return href
    ? el("a", { class: cls, href, target: "_blank", rel: "noopener noreferrer" }, ...inside)
    : el("button", { class: cls, type: "button", "data-does": does }, ...inside);
}

export class View {
  private readonly now = el("div", "now");
  private shown: Shown | null = null;
  private next: Shown | null = null;
  /** Something has begun, and the box still shows what was there before it. */
  private patience: { saving: boolean; timer: ReturnType<typeof setTimeout> } | null = null;
  private bar: { fill: HTMLElement; line: HTMLElement; part: HTMLElement } | null = null;
  private frame = 0;
  private said: ReturnType<typeof setTimeout> | undefined;

  /** `type`: what the field for a name says now. */
  constructor(private readonly box: HTMLElement, press: (action: Action) => void, type: (name: string) => void) {
    const over = el("div", { class: "now drop", "aria-hidden": "true" }, el("div", "say", el("div", "art", logo()), el("div", "big", "Let go")));
    const outline = svg("dashes", undefined, ["rect", {}]);
    box.replaceChildren(outline, this.now, over);
    box.addEventListener("click", ({ target }) => {
      if (this.patience) return;
      const clicked = target as Element;
      const pressed = clicked.closest<HTMLElement>("[data-does]");
      if (pressed) press(pressed.dataset.does as Action);
      else if (this.shown?.screen.waits && outline.getClientRects().length) press("files"); // the phone's layout has no outline
    });
    box.addEventListener("input", ({ target }) => type((target as HTMLInputElement).value));
    box.addEventListener("submit", (e) => {
      e.preventDefault();
      if (!this.patience) press("make");
    });
  }

  /** The step that the box shows. */
  get at(): Step["at"] | undefined {
    return this.shown?.step.at;
  }

  show(step: Step, screen: Screen): void {
    this.next = { step, screen };
    const { shown } = this;
    if (step.at === "work" && shown && !shown.screen.code && !(shown.step.at === "work" && shown.step.doing === step.doing && shown.step.place?.n === step.place?.n)) {
      // Something has begun. What's there stays for a moment, but can't be pressed any more. Only a recovery code goes at once.
      const saving = isSaving(this.next);
      if (this.patience?.saving === saving) return;
      clearTimeout(this.patience?.timer);
      this.patience = { saving, timer: setTimeout(() => this.draw(), saving ? WHILE_SAVING : PATIENCE) };
      this.now.setAttribute("aria-busy", "true");
    } else if (step.at === "work" && this.bar) {
      this.frame ||= requestAnimationFrame(() => this.move());
    } else if (step.at === "ready" && !step.failed && JSON.stringify(shown?.screen) === JSON.stringify(screen)) {
      // It was saved or shared, and the same screen stays. So it doesn't come in anew.
      this.shown = this.next;
      this.still();
    } else this.draw();
  }

  /** What's in the box can be pressed again. */
  private still(): void {
    clearTimeout(this.patience?.timer);
    this.patience = null;
    this.now.removeAttribute("aria-busy");
  }

  /** Puts the reader of the page, or the keyboard, at the start of what the box says, or into the field that they can fill in. */
  focus(): void {
    this.now.querySelector<HTMLElement>(this.shown?.screen.called?.ready ? ".called" : "h1")?.focus();
  }

  /** Says on one of the blue or white buttons how it went, for a moment. */
  confirm(action: Action, label: string): void {
    const text = this.now.querySelector(`[data-does="${action}"] span`);
    const { buttons = [], link } = this.shown?.screen ?? {};
    const own = [...buttons, link?.button].find((b) => b?.does === action);
    if (!text || !own) return;
    text.textContent = label;
    clearTimeout(this.said);
    this.said = setTimeout(() => (text.textContent = own.label), 1600);
  }

  private move(): void {
    this.frame = 0;
    const { bar, next } = this;
    if (!bar || next?.screen.bar === undefined) return;
    const percent = Math.floor(next.screen.bar * 100);
    bar.fill.style.width = `${next.screen.bar * 100}%`;
    bar.line.setAttribute("aria-valuenow", String(percent));
    bar.part.textContent = next.screen.part ?? "";
  }

  private draw(): void {
    this.still();
    const { step, screen } = this.next!;
    const before = this.shown;
    this.shown = this.next;
    const { icon: art, title, text, facts, name, called, bar, part, code, link, list, cards, note, buttons, low = [], x, waits } = screen;

    const say = el("div", "say", el("div", art === "problem" ? "art bad" : "art", picture(art)), el("h1", { tabindex: "-1" }, title));
    if (name) say.append(nameLine(name));
    if (text?.length) say.append(el("p", "", text.join(" ")));
    if (facts) say.append(el("p", "", ...dotted(facts)));
    if (called) say.append(nameField(called, title));
    this.bar = null;
    if (bar !== undefined) {
      const fill = el("div");
      const line = el("div", { class: "bar", role: "progressbar", "aria-label": title, "aria-valuemin": "0", "aria-valuemax": "100" }, fill);
      this.bar = { fill, line, part: el("p", "part") };
      say.append(line, this.bar.part);
      this.move();
    } else if (part) say.append(el("p", "part", part));
    if (code) say.append(el("ol", "words24", ...code.split(" ").map((word) => el("li", "", word))));
    const field = link && el("input", { class: "url", readonly: "readonly", value: link.url, "aria-label": "Your link" });
    field?.addEventListener("click", () => setTimeout(() => field.select())); // only after the browser has put its cursor there
    if (list) say.append(el("ul", "list", ...list.map((line) => el("li", "", line))));
    if (cards) {
      say.append(el("ul", "cards", ...cards.map((card) =>
        el("li", "", el("div", "what", icon(card.icon), el("strong", "", card.title)), el("span", "", card.text), button(card.button, "btn"), button(card.low, "low")))));
    }
    if (note) {
      const { before, link: label, href, download, after } = note;
      say.append(el("p", "note", before, el("a", download ? { href, download } : { href, target: "_blank" }, label), after));
    }

    const act = el("div", "act",
      ...(link ? [el("p", "lead", link.lead), el("div", "field", field, button(link.button, "in"))] : []),
      buttons.length > 0 && el("div", "ways", ...buttons.map((b) => button(b, "btn"))),
      el("div", "lows",
        ...low.map((b) => button(b, "low")),
        x && el("button", { class: "low x", type: "button", "data-does": "close", "aria-label": x, title: x }, icon("close"), el("span", "", x)),
      ),
    );
    this.now.replaceChildren(say, act);
    const calm = !before || isSaving(before) || isSaving(this.shown);
    this.box.className = `box at-${step.at}${waits ? " waits" : ""}${calm ? "" : " moving"}`;
    this.box.dataset.at = step.at;
    if (!before) return;
    scrollTo(0, 0); // a long step before this one may have been scrolled
    this.focus();
  }
}
