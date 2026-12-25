// Phosphor icons (public/symbols, MIT), cropped to the drawing and used as
// masks so they take the text colour.

const SIZES: Record<string, [number, number]> = {
  "app-window": [208, 176], "arrow-counter-clockwise": [208, 192], "battery-charging": [248, 144],
  "battery-low": [248, 144], "bell-ringing": [201, 216], broadcast: [240, 174], "caret-down-bold": [185, 105],
  "chart-line": [209, 176], cloud: [240, 176], coffee: [224, 208], "coffee-fill": [224, 208],
  "device-mobile": [144, 224], gauge: [224, 152], "gear-six": [224, 209], "hard-drive": [224, 128],
  keyboard: [224, 160], laptop: [224, 168], leaf: [192, 192], "leaf-fill": [184, 192], lightning: [176, 240],
  "lightning-fill": [176, 240], "lock-simple-fill": [192, 216], "push-pin": [208, 208], "qr-code": [176, 176],
  question: [208, 208], "sliders-horizontal": [192, 161], "terminal-window": [208, 176],
  "thermometer-simple": [128, 240], "wifi-high-bold": [232, 176],
};

/** An inline symbol `height` px tall, in the current text colour. */
export function symbolHTML(name: string, height = 14, extraClass = ""): string {
  const [w, h] = SIZES[name] ?? [1, 1];
  const width = +((height * w) / h).toFixed(2);
  return `<i class="sf ${extraClass}" aria-hidden="true" style="width:${width}px;height:${height}px;-webkit-mask-image:url(/symbols/${name}.svg);mask-image:url(/symbols/${name}.svg)"></i>`;
}
