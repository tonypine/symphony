// The XPath 1.0 that source_model.mjs xpathOf writes, evaluated over a parsed page source as
// UiAutomator2 evaluates it on the device: `//*[condition]` from the root or `.//*[condition]` from
// an element, the condition made of or, and, not(), parentheses, @attribute, string literals, =,
// contains(), concat(), translate(), normalize-space() and `.//*[condition]` (whether any node under it matches), and
// `ancestor::*[condition]` from an element. A node's package is its window's, as UiAutomator2 gives every node one.
import { flatten } from "../lib/source_model.mjs";

const TOKEN = /\s*(?:("[^"]*"|'[^']*')|(@[\w-]+)|([\w-]+)\(|(\.\/\/\*\[)|(\(|\)|\]|,|=))/y;

function tokensOf(text) {
  const tokens = [];
  TOKEN.lastIndex = 0;
  while (TOKEN.lastIndex < text.trimEnd().length) {
    const at = TOKEN.lastIndex;
    const match = TOKEN.exec(text);
    if (!match) throw new Error(`cannot read the XPath at ${text.slice(at, at + 20)}`);
    const [, literal, attribute, call, descendant, punctuation] = match;
    if (literal) tokens.push({ literal: literal.slice(1, -1) });
    else if (attribute) tokens.push({ attribute: attribute.slice(1) });
    else if (call) tokens.push({ call });
    else if (descendant) tokens.push({ descendant: true });
    else tokens.push({ punctuation });
  }
  return tokens;
}

// The condition as a function of a node.
function parse(tokens) {
  let at = 0;
  const peek = () => tokens[at];
  const take = (punctuation) => {
    if (tokens[at]?.punctuation !== punctuation) throw new Error(`expected ${punctuation} at token ${at}`);
    at += 1;
  };
  const isWord = (word) => tokens[at]?.attribute === undefined && tokens[at]?.literal === undefined && tokens[at]?.word === word;

  function value() {
    const token = peek();
    at += 1;
    if (token.literal !== undefined) return () => token.literal;
    if (token.attribute !== undefined) return (node) => node.attributes[token.attribute];
    if (["concat", "contains", "translate", "normalize-space"].includes(token.call)) {
      const parts = [value()];
      while (peek()?.punctuation === ",") {
        take(",");
        parts.push(value());
      }
      take(")");
      if (token.call === "concat") return (node) => parts.map((part) => part(node) ?? "").join("");
      if (token.call === "normalize-space") return (node) => (parts[0](node) ?? "").replace(/[ \t\r\n]+/g, " ").replace(/^ | $/g, "");
      if (token.call === "translate") {
        return (node) => {
          const [from, to] = [Array.from(parts[1](node)), Array.from(parts[2](node))];
          return Array.from(parts[0](node) ?? "", (letter) => (from.includes(letter) ? (to[from.indexOf(letter)] ?? "") : letter)).join("");
        };
      }
      return (node) => (parts[0](node) ?? "").includes(parts[1](node) ?? "");
    }
    throw new Error(`unexpected ${JSON.stringify(token)}`);
  }

  function unary() {
    const token = peek();
    if (token.call === "not") {
      at += 1;
      const inner = or();
      take(")");
      return (node) => !inner(node);
    }
    if (token.descendant) {
      at += 1;
      const inner = or();
      take("]");
      return (node) => flatten(node).slice(1).some(inner);
    }
    if (token.punctuation === "(") {
      at += 1;
      const inner = or();
      take(")");
      return inner;
    }
    const left = value();
    // A bare attribute is whether the node has it; contains() is its own truth.
    if (peek()?.punctuation !== "=") return token.attribute !== undefined ? (node) => left(node) !== undefined : (node) => left(node) === true;
    take("=");
    const right = value();
    return (node) => left(node) !== undefined && right(node) !== undefined && left(node) === right(node);
  }

  function chain(word, operand, combine) {
    return () => {
      const operands = [operand()];
      while (isWord(word)) {
        at += 1;
        operands.push(operand());
      }
      return operands.length === 1 ? operands[0] : (node) => combine(operands, node);
    };
  }
  const and = chain("and", unary, (operands, node) => operands.every((each) => each(node)));
  const or = chain("or", and, (operands, node) => operands.some((each) => each(node)));
  const condition = or();
  if (at !== tokens.length) throw new Error(`unread tokens from ${at}`);
  return condition;
}

// The words and and or, which TOKEN reads as nothing: split out before tokenizing.
function withWords(text) {
  const tokens = [];
  for (const piece of text.split(/("[^"]*"|'[^']*')/)) {
    if (/^["']/.test(piece)) tokens.push(...tokensOf(piece));
    else for (const part of piece.split(/\b(and|or)\b/)) part === "and" || part === "or" ? tokens.push({ word: part }) : part.trim() && tokens.push(...tokensOf(part));
  }
  return tokens;
}

function withPackages(node, inherited = null) {
  const own = node.attributes.package ?? inherited;
  if (own !== null) node.attributes.package = own;
  for (const child of node.children) withPackages(child, own);
}

// The nodes under (and with) from that the XPath matches, in document order; for
// `ancestor::*[condition]`, the nodes above from that match, outermost first.
// `(xpath)[position() <= n]` keeps the first n.
export function evaluateXPath(xpath, root, from = root) {
  const limited = /^\(([\s\S]*)\)\[position\(\) <= (\d+)\]$/.exec(xpath);
  if (limited) return evaluateXPath(limited[1], root, from).slice(0, Number(limited[2]));
  withPackages(root);
  const ancestors = /^ancestor::\*\[([\s\S]*)\]$/.exec(xpath);
  if (ancestors) {
    const condition = parse(withWords(ancestors[1]));
    return flatten(root).filter((node) => node !== from && node.type !== "hierarchy" && flatten(node).includes(from) && condition(node));
  }
  const match = /^(\.?)\/\/\*\[([\s\S]*)\]$/.exec(xpath);
  if (!match) throw new Error(`not an XPath xpathOf writes: ${xpath}`);
  const condition = parse(withWords(match[2]));
  return flatten(from).filter((node) => node.type !== "hierarchy" && condition(node));
}
