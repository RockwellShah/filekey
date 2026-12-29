// Everything One box says: the picture, the words and the buttons of every step. flow.ts decides which step comes next, and
// view.ts draws what's described here.
import type { Action, Made, Place, Step, Why } from "./flow.js";

export type Icon = "logo" | "locked" | "unlocked" | "key" | "shield" | "check" | "problem" | "inbox" | "plane" | "download" | "copy" | "share";

export interface Button {
  does: Action;
  label: string;
  icon?: Icon;
  /** The blue one. */
  main?: boolean;
  /** It's a link to somewhere else, and opens there in a new tab. */
  href?: string;
}

export interface Screen {
  icon: Icon;
  title: string;
  /** Sentence by sentence, so that a line breaks between two of them where it can. */
  text?: string[];
  /** A few words in a row, with dots between them. */
  facts?: string[];
  /** A file's name on a line of its own, with a few words before it. */
  name?: { before?: string; name: string };
  /** How far it is, from 0 to 1. */
  bar?: number;
  /** A small line under all that. */
  part?: string;
  /** The recovery code. */
  code?: string;
  /** The link to send, with a button of its own. `lead` says what to do with it. */
  link?: { url: string; lead: string; button: Button };
  list?: string[];
  /** What to do, one thing after the other. */
  steps?: string[];
  /** Small print, with a link in it that opens in a new tab, or that's a download. */
  note?: { before: string; link: string; href: string; download?: string; after?: string };
  /** Side by side, and on top of each other where there's no room. */
  buttons: Button[];
  /** Below them, as plain text. */
  low?: Button[];
  /** What the X in the corner does. On a phone, it's written out under the buttons instead. */
  x?: string;
  /** The box is waiting for files to be dropped. Then it has an outline, and all of it can be clicked. */
  waits?: boolean;
}

const FILES: Button = { does: "files", label: "Choose Files", main: true };
const FOLDER: Button = { does: "folder", label: "Choose Folder" };
/** Back to where it started. */
const DONE: Button = { does: "close", label: "Done", main: true };
const WORKS: Button = { does: "works", label: "See What Works", main: true };
const SKIP: Button = { does: "skip", label: "Skip This File" };
const NEXT: Button = { does: "skip", label: "Next File", main: true };
const DOWNLOAD: Button = { does: "download", label: "Save to Downloads" };
const KEEP_OPEN = "Keep this page open until the download is done.";
const ONLY_YOU = "Only you can open it.";
/** The browser empties a file as soon as it's chosen to be replaced. Nobody can tell whether there was one. */
const REPLACED = "If you were replacing a file, it’s already gone.";
const RECOVERY_TOOL = { link: "recovery tool", href: "/recover.html", download: "filekey-offline-recovery.html" };

const several = (place?: Place): place is Place => !!place && place.of > 1;
const placeOf = (place?: Place) => (several(place) ? `${place.n} of ${place.of}` : undefined);
/** There are more files behind this one. */
const goesOn = (place?: Place) => !!place && place.n < place.of;
/** What was encrypted is still there, too. `sure`: and what came out is where it should be. */
const originalOf = ({ made, many, original }: { made: Made; many: boolean; original: boolean }, sure = true) =>
  (made !== "encrypted" || !original ? [] : [
    sure ? `Your original${many ? "s are" : " is"} still there, not encrypted.` : `Make sure it’s there before you delete your original${many ? "s" : ""}.`,
  ]);

function forWhat(why: Why): { text: string[] } | { name: { before: string; name: string } } {
  if (why.to === "code") return { text: ["to show your recovery code"] };
  if (why.to === "link") return { text: ["to make your link"] };
  return { name: { before: `to ${why.to} `, name: why.name } };
}

export function bytes(n: number): string {
  if (n >= 1024 ** 3) return `${(n / 1024 ** 3).toFixed(1)} GB`;
  if (n >= 1024 ** 2) return `${Math.round(n / 1024 ** 2)} MB`;
  return `${Math.ceil(n / 1024)} KB`;
}

const DOING = { reading: "One moment…", encrypting: "Encrypting…", decrypting: "Decrypting…", saving: "Saving…" };

export interface Where {
  /** This is the page that somebody's link opens. */
  guest: boolean;
  /** A phone or a tablet, where nothing gets dropped. */
  touch: boolean;
  /** The browser can choose folders. */
  folders: boolean;
}

export function screenOf(step: Step, { guest, touch, folders }: Where): Screen {
  const choose = folders ? [FOLDER, FILES] : [FILES];
  switch (step.at) {
    case "start":
      if (guest) {
        return {
          icon: "logo", waits: !touch, buttons: choose,
          title: touch ? "Add files to encrypt them" : "Drop files in to encrypt them",
          text: ["Only the person who sent you this link can open them.", ...(step.keepOpen ? [KEEP_OPEN] : [])],
        };
      }
      return {
        icon: "logo", waits: !touch, buttons: choose,
        title: "Encrypt files with Passkeys",
        ...(step.keepOpen ? { text: [KEEP_OPEN] } : { facts: ["Free", "Offline", "Open Source"] }),
      };

    case "which": {
      const { why, known, place } = step;
      const use: Button = { does: "use", label: "Use Existing Passkey", main: known };
      const create: Button = { does: "create", label: "Create New Passkey", main: !known };
      return {
        icon: "key", x: "Cancel",
        ...("name" in why
          ? { title: known ? "Encrypt with your passkey" : "Encrypt with a passkey", name: { name: why.name }, text: known ? [] : ["No account, no password."] }
          : { title: "Your link needs a passkey", text: ["Only your passkey opens what people send you."] }),
        part: placeOf(place),
        buttons: known ? [create, use] : [use, create],
        low: goesOn(place) ? [SKIP] : [],
      };
    }

    case "ask": {
      const { why, make, press, place } = step;
      return {
        icon: "key", x: "Cancel",
        ...("name" in why && !make
          ? { title: `${why.to === "encrypt" ? "Encrypt" : "Decrypt"} with your passkey`, name: { name: why.name } }
          : { title: make ? "Save your new passkey" : "Use your passkey", ...forWhat(why) }),
        part: placeOf(place),
        buttons: press ? [{ does: "use", label: "Use My Passkey", main: true }] : [],
        low: press && goesOn(place) ? [SKIP] : [],
      };
    }

    case "shutout": {
      const again: Button = { does: "use", label: "Try Again", main: true };
      const screen: Screen = {
        icon: "key", x: "Cancel",
        title: "Try your passkey again?",
        name: "name" in step.why ? { name: step.why.name } : undefined,
        buttons: [again], low: goesOn(step.place) ? [SKIP] : [],
      };
      // A new passkey is no help with what an old one encrypted.
      if (step.why.to === "code") return { ...screen, text: ["Your recovery code is made from it."] };
      if (step.why.to === "decrypt") {
        return {
          ...screen, text: ["This file needs the passkey that encrypted it."],
          note: { before: "Lost it? Your recovery code opens the file in the ", ...RECOVERY_TOOL, after: "." },
        };
      }
      return { ...screen, text: ["A new one won’t open files you’ve already encrypted."], buttons: [{ does: "create", label: "Create a New Passkey" }, again] };
    }

    case "work": {
      const { doing, name, done, total, place } = step;
      if (doing === "reading") return { icon: "logo", x: "Cancel", title: DOING.reading, buttons: [] };
      const far = `${bytes(done)} of ${bytes(total)}`;
      return {
        icon: "logo", x: "Cancel", buttons: [],
        title: DOING[doing],
        name: { name },
        bar: total ? done / total : 0,
        part: several(place) ? `${far}, file ${placeOf(place)}` : far,
      };
    }

    case "ready": {
      const { made, name, send, failed, emptied, place } = step, forThem = made === "forThem";
      const save: Button = { does: "save", label: "Save", icon: "download", main: !(forThem && send) };
      const share: Button = { does: "send", label: forThem ? "Send…" : "Share", icon: "share", main: forThem };
      const wrong = [
        ...(failed === "save" ? ["It couldn’t be saved there.", "Try another place."] : []),
        ...(failed === "send" ? [`${forThem ? "Sending" : "Sharing"} didn’t work.`, "You can save it instead."] : []),
        ...(emptied ? [REPLACED] : []),
      ];
      return {
        icon: made === "decrypted" ? "unlocked" : "locked", x: "Start Over",
        title: made === "decrypted" ? "Decrypted" : made === "encrypted" ? "Encrypted with your passkey" : "Encrypted",
        name: { name },
        // Whoever shares it should know that before, not after.
        text: wrong.length ? wrong : made === "encrypted" && send ? [ONLY_YOU] : [],
        part: placeOf(place),
        buttons: !send ? [save] : forThem ? [save, share] : [share, save],
        low: [...(failed === "save" ? [DOWNLOAD] : []), ...(goesOn(place) ? [SKIP] : [])],
      };
    }

    case "sure":
      return {
        icon: step.made === "decrypted" ? "unlocked" : "locked", x: "Cancel",
        title: "Start over without saving?",
        name: { name: step.name },
        text: step.emptied ? [REPLACED] : [],
        part: placeOf(step.place),
        buttons: [{ does: "restart", label: "Start Over" }, { does: "save", label: "Save", icon: "download", main: true }],
      };

    case "saved": {
      const { made, name, how } = step, sure = how === "saved"; // of a download, the browser doesn't say how it went
      const more = step.keepOpen ? [KEEP_OPEN] : [];
      const then = { buttons: [DONE], low: [{ does: "again", label: "Save Again" }] } satisfies Partial<Screen>;
      if (made === "forThem") {
        return { icon: "plane", title: "Now send it to them", text: [sure ? "Any way you like." : "Look for it in your downloads.", "Only they can open it.", ...more], ...then };
      }
      return {
        icon: sure ? "check" : "download",
        title: sure ? "Saved" : "Check your downloads",
        text: [...originalOf(step, sure), ...more],
        name: made === "decrypted" || !sure ? { name } : undefined,
        ...then,
      };
    }

    case "sent": {
      const { made, name } = step, forThem = made === "forThem";
      return {
        icon: "check",
        title: "All set",
        text: [...(forThem ? ["Only they can open it."] : originalOf(step)), ...(step.keepOpen ? [KEEP_OPEN] : [])],
        name: made === "decrypted" ? { name } : undefined,
        buttons: [DONE], low: [{ does: "send", label: forThem ? "Send Again…" : "Share Again" }],
      };
    }

    case "offer": {
      const { after } = step;
      // From the menu it can also be somebody who has a code already, and no passkey any more.
      if (!after) {
        return {
          icon: "shield",
          title: "Your recovery code",
          text: ["If you lose your passkey, it’s the only way back into your files."],
          note: { before: "Have one already? You use it in the ", ...RECOVERY_TOOL, after: "." },
          buttons: [{ does: "use", label: "Show My Code", main: true }],
          low: [{ does: "close", label: "Done" }],
        };
      }
      const thing = `One ${after.more ? "more" : "last"} thing`;
      return {
        icon: "shield",
        title: after.how === "saved" ? `Saved. ${thing}` : thing,
        text: ["If you lose your passkey, a recovery code is the only way back into your files.", ...(after.keepOpen ? [KEEP_OPEN] : [])],
        buttons: [{ does: "use", label: "Get My Recovery Code", main: true }],
        low: [{ does: "close", label: "Not Now" }],
      };
    }

    case "code":
      return {
        icon: "shield",
        title: "Your recovery code",
        text: ["Anyone who has it can open your files.", "Keep it somewhere safe.", ...(step.several ? ["Each of your passkeys has its own."] : [])],
        code: step.code,
        note: { before: "You use it in the ", ...RECOVERY_TOOL, after: ", which works even without filekey.app." },
        buttons: [{ does: "copy", label: "Copy", icon: "copy", main: true }],
        low: [{ does: "close", label: "Done" }],
      };

    case "link": {
      const { link: url, send } = step;
      return {
        icon: "inbox",
        title: "Get files from someone",
        text: ["They don’t need FileKey, and only you can open what they send back."],
        link: { url, lead: "Send them this link.", button: { does: "copy", label: "Copy", icon: "copy", main: !send } },
        buttons: send ? [{ does: "sendLink", label: "Send Link…", icon: "share", main: true }] : [],
        low: [{ does: "close", label: "Done" }],
      };
    }

    case "how": {
      const drop = touch ? "Choose" : "Drop in";
      return {
        icon: "logo",
        title: "How it works",
        steps: guest
          ? [`${drop} the files you want to send. Your browser encrypts them.`, "Save the encrypted file, and send it any way you like.", "Only the person who sent you this link can open it."]
          : [`${drop} a file${folders ? " or a folder" : ""}. Your passkey encrypts it.`, "Save the encrypted file wherever you like.", `${drop} the encrypted file, and your passkey decrypts it.`],
        note: { before: "It all happens on your device. Nothing is uploaded. ", link: "More questions?", href: "/#faq" },
        buttons: [{ does: "close", label: "Got It", main: true }],
      };
    }

    case "works":
      return {
        icon: "key",
        title: "What works",
        list: [
          "iPhone and iPad: iOS 18.4 or later",
          "Mac: macOS 15 or later, in Safari, Chrome or Firefox",
          "Windows: Windows 11 with the latest updates, in Chrome, Edge or Firefox",
          "Android: Chrome, with Google Password Manager",
          "Any computer: a security key, such as a YubiKey, in Chrome, Edge or Firefox",
        ],
        buttons: [], low: [{ does: "close", label: "Done" }],
      };

    case "trouble": {
      const { why, place } = step;
      const skip = goesOn(place) ? [SKIP] : [];
      const onward = goesOn(place) ? [NEXT] : [FILES];
      const say = (title: string, text: string[], buttons: Button[], more: Partial<Screen> = {}): Screen => ({
        icon: "problem", x: step.over ? "Close" : "Cancel", title, text: step.keepOpen ? [...text, KEEP_OPEN] : text,
        part: placeOf(place), buttons, low: skip, ...more,
      });
      /** The same about a file, and it says which one. It may just be the wrong one. */
      const file = step.file ?? ("name" in why ? why.name : "");
      const about = (title: string, text: string[], buttons: Button[], low: Button[] = []) => say(title, text, buttons, { low, name: file ? { name: file } : undefined });
      switch (step.what) {
        case "wrongPasskey":
          return about("It didn’t open", ["It was encrypted with a different passkey, or it’s damaged."], [{ does: "other", label: "Try Another Passkey", main: true }], skip);
        case "oldFile":
          return about("This one needs the old FileKey", ["An earlier version encrypted it.", "Your passkey works there too."],
            [{ does: "leave", label: `Open ${step.site}`, href: `https://${step.site}`, main: true }], skip);
        case "unknownFile":
          return about("This file can’t be opened", ["It’s damaged, or a newer FileKey made it."], onward);
        case "otherSite":
          return about("It’s from another site", ["It only opens on the site where it was encrypted."], onward);
        case "noSpace":
          return about("There isn’t enough space", ["Your browser can’t hold a file this big.", "Free up some space, or use a window that isn’t private."], onward);
        case "unreadable":
          return about("FileKey can’t read it", ["It may have been moved or changed.", "Choose it again."], onward);
        case "failed":
          return about("Something went wrong", ["Your file is still as it was."], [{ does: "retry", label: "Try Again", main: true }], skip);
        case "noPrf":
          return say("This browser can’t do it yet", ["It’s missing something that FileKey needs for passkeys.", "Updating it usually helps."], [WORKS]);
        case "passkeyNoPrf":
          return say("This passkey won’t work", ["It can’t encrypt files.", "Try another one."], [{ does: "other", label: "Try Another Passkey", main: true }], { low: [...skip, { ...WORKS, main: false }] });
        case "otherPasskey":
          return say("That’s a different passkey", ["Use the one that encrypts your files here."], [{ does: "use", label: "Try Again", main: true }]);
        case "notCreated":
          return say("Your passkey wasn’t saved", ["Something went wrong in your browser."], [{ does: "other", label: "Try Again", main: true }]);
        case "noPasskeys":
          return say("This browser can’t use passkeys", ["FileKey needs them to encrypt your files."], [WORKS], { x: undefined });
        case "notSecure":
          return say("This page isn’t secure", ["Passkeys only work on a page that starts with https."], [], { x: undefined });
        case "badLink":
          return say("This link doesn’t work", ["It may have been cut off.", "Ask for a new one."], [], { x: undefined });
      }
    }
  }
}
