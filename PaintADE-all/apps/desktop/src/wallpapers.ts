export const WALLPAPERS = [
  {
    id: "observatory",
    name: "Pixel Observatory",
    description: "A quiet night sky over the PaintADE canvas.",
    src: "/wallpapers/paintade-pixel-observatory.png",
  },
  {
    id: "arcade-city",
    name: "Arcade City",
    description: "A brighter city skyline with a little more color.",
    src: "/wallpapers/paintade-arcade-city.png",
  },
  {
    id: "circuit-garden",
    name: "Circuit Garden",
    description: "A green and cyan pixel landscape.",
    src: "/wallpapers/paintade-circuit-garden.png",
  },
  {
    id: "terminal-forest",
    name: "Terminal Forest",
    description: "A deeper, calmer forest palette.",
    src: "/wallpapers/paintade-terminal-forest.png",
  },
] as const;

export type WallpaperId = (typeof WALLPAPERS)[number]["id"];

export const DEFAULT_WALLPAPER: WallpaperId = "observatory";

export function resolveWallpaper(value: unknown) {
  return WALLPAPERS.find((wallpaper) => wallpaper.id === value) ?? WALLPAPERS[0];
}
