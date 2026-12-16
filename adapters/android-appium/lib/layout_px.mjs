// Every coordinate, frame, size and distance on the wire is in the px an app is laid out in
// (protocol.schema.json, units); on Android that is a dp, and UiAutomator2 and adb speak the screen's
// own pixels, `density` to each. inLayoutPx gives a driver that works in the screen's pixels the
// protocol's unit: what comes in is multiplied by the density, to a whole pixel, and what goes out
// divided. The density is asked for only by a call that carries a coordinate.
import { TOOLS } from "./protocol.mjs";

const COORDINATE_KEYS = new Set(["frame", "scroll_area", "crop", "point", "moved"]);
const CARRIES = /"(point|crop|frame|scroll_area|moved|x|y)":/;

const carriesCoordinates = (value) => value !== undefined && CARRIES.test(JSON.stringify(value));
const eachSide = (sides, convert) => Object.fromEntries(Object.entries(sides).map(([side, length]) => [side, convert(length)]));

// Every frame, point and distance in value, through `convert`; a picture's own size is none of them.
function converted(value, convert) {
  if (Array.isArray(value)) return value.map((each) => converted(each, convert));
  if (value === null || typeof value !== "object") return value;
  return Object.fromEntries(Object.entries(value).map(([key, inner]) => [key, COORDINATE_KEYS.has(key) && inner ? eachSide(inner, convert) : converted(inner, convert)]));
}

export function inLayoutPx(driver, densityOf) {
  const wrapped = Object.create(driver);
  for (const method of Object.keys(TOOLS)) {
    if (typeof driver[method] !== "function") continue;
    wrapped[method] = async (params = {}, ...rest) => {
      const askedDensity = carriesCoordinates(params) ? await densityOf() : null;
      const toPixels = (length) => Math.round(length * askedDensity);
      const asked = askedDensity ? converted(params, toPixels) : params;
      // A scroll's distances stand beside its target.
      for (const way of ["x", "y"]) if (method === "scroll" && way in params) asked[way] = toPixels(params[way]);
      const result = await driver[method](asked, ...rest);
      if (!carriesCoordinates(result)) return result;
      const density = askedDensity ?? (await densityOf());
      return converted(result, (length) => Math.round((length / density) * 100) / 100);
    };
  }
  return wrapped;
}
