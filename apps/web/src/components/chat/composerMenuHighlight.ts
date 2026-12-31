import { createStore, useStore } from "zustand";
import { ID_RETOUR } from "../j3/menuSlash.logic";

const NO_HIGHLIGHT = {
  highlightedItemId: null as string | null,
  highlightedSearchKey: null as string | null,
};

/**
 * The suggestion the user moved to and the search it belongs to. Kept outside React state so
 * moving it renders two rows, not the composer.
 */
export function createComposerMenuHighlight() {
  const store = createStore(() => NO_HIGHLIGHT);
  return { ...store, clear: () => store.setState(NO_HIGHLIGHT) };
}

export type ComposerMenuHighlight = ReturnType<typeof createComposerMenuHighlight>;

export function resolveComposerMenuActiveItemId(input: {
  items: ReadonlyArray<{ id: string }>;
  highlightedItemId: string | null;
  currentSearchKey: string | null;
  highlightedSearchKey: string | null;
  /** Faux pour « / » : sa description ne doit s'ouvrir que si on va chercher une ligne. */
  selectsFirst: boolean;
}): string | null {
  if (
    input.currentSearchKey === input.highlightedSearchKey &&
    input.highlightedItemId &&
    input.items.some((item) => item.id === input.highlightedItemId)
  ) {
    return input.highlightedItemId;
  }

  return input.selectsFirst ? (input.items[0]?.id ?? null) : null;
}

/** La première flèche arrive sur la première entrée d'une section ouverte, pas sur le retour. */
export function nextComposerMenuIndex(
  items: ReadonlyArray<{ id: string }>,
  activeItemId: string | null,
  key: "ArrowDown" | "ArrowUp",
): number {
  const current = items.findIndex((item) => item.id === activeItemId);
  if (current === -1) {
    if (key === "ArrowUp") return items.length - 1;
    return items[0]?.id === ID_RETOUR && items.length > 1 ? 1 : 0;
  }
  return (current + (key === "ArrowDown" ? 1 : -1) + items.length) % items.length;
}

export function useComposerMenuActiveItemId(
  highlight: ComposerMenuHighlight,
  items: ReadonlyArray<{ id: string }>,
  currentSearchKey: string | null,
  selectsFirst: boolean,
) {
  return useStore(highlight, (state) =>
    resolveComposerMenuActiveItemId({ items, currentSearchKey, selectsFirst, ...state }),
  );
}
