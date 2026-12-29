import { type SpaceImage, type SpaceSlide, WS_METHODS } from "@hal-c2/contracts";

const SEE = "see";
const TAKE_OFF = "off";
/** Before an image's id, so none can be taken for the answers above. */
const IMAGE = "image:";

/** The image a slide can show beside its text: one of its Space's own. */
export interface SpaceSlideImages {
  /** What the slide says of its image in words, or null when it has none. */
  readonly text: (slide: SpaceSlide) => string | null;
  readonly see: (slide: SpaceSlide | undefined) => void;
  /** Asks which image the slide shows; one it has can be seen, replaced or taken off. */
  readonly choose: (slide: SpaceSlide | undefined) => void;
}

export function createSpaceSlideImages(options: {
  /** Every image of the open Space, those in its trash too. */
  readonly images: () => ReadonlyArray<SpaceImage>;
  readonly show: (image: SpaceImage | undefined) => void;
  /** The slide as it is now, or undefined once it is gone or another Space is open. */
  readonly now: (slide: SpaceSlide) => SpaceSlide | undefined;
  readonly spaceId: () => string | null;
  /** Asks the Space's machine, and says why when it refuses. */
  readonly send: (method: string, payload: unknown) => Promise<unknown>;
  readonly status: (text: string, kind: "info" | "warning") => void;
  readonly menu: (spec: {
    readonly title: string;
    readonly searchable: true;
    readonly options: Array<{ label: string; value: string }>;
    readonly onChoose: (value: string) => void;
  }) => void;
}): SpaceSlideImages {
  const imageOf = (slide: SpaceSlide) =>
    options.images().find((image) => image.id === slide.imageId);

  const see = (slide: SpaceSlide | undefined) => {
    if (slide?.imageId) options.show(imageOf(slide));
    else options.status("This slide has no image · i on the slide picks one", "info");
  };

  return {
    text: (slide) => {
      if (!slide.imageId) return null;
      const image = imageOf(slide);
      if (!image) return "[image: it was deleted]";
      return image.trashedAt === null
        ? `[image: ${image.name}]`
        : `[image: ${image.name} is in the trash]`;
    },
    see,
    choose: (slide) => {
      if (!slide) {
        options.status("Select a slide to put an image on it.", "info");
        return;
      }
      const images = options.images();
      const had = slide.imageId ?? null;
      if (had === null && images.length === 0) {
        options.status("This Space has no images yet: v shows them, to add one.", "info");
        return;
      }
      const spaceId = options.spaceId();
      const listed = (trashed: boolean) =>
        images
          .filter((image) => (image.trashedAt !== null) === trashed && image.id !== had)
          .map((image) => ({
            label: trashed ? `${image.name} (in the trash)` : image.name,
            value: `${IMAGE}${image.id}`,
          }));
      options.menu({
        title: had === null ? "Put an image on the slide" : "The slide's image",
        searchable: true,
        options: [
          ...(had === null
            ? []
            : [
                { label: "See it", value: SEE },
                { label: "Take it off the slide", value: TAKE_OFF },
              ]),
          ...listed(false),
          ...listed(true),
        ],
        onChoose: (value) => {
          const now = options.now(slide);
          // What was chosen was about the image the menu was opened on, not its successor.
          if (!now || (now.imageId ?? null) !== had) {
            options.status(
              now
                ? "This slide's image was changed meanwhile, so nothing was done."
                : "This slide was deleted meanwhile.",
              "warning",
            );
          } else if (value === SEE) see(now);
          else {
            const imageId = value === TAKE_OFF ? null : value.slice(IMAGE.length);
            void options.send(WS_METHODS.spaceSlideUpdate, { spaceId, slideId: slide.id, imageId });
          }
        },
      });
    },
  };
}
