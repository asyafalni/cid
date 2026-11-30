import { createContext, useContext } from 'react';

/** The top bar's place for a page's own search (the home's): the element,
 *  once drawn, for a portal. The shell provides it. */
export const TopbarSlot = createContext<HTMLElement | null>(null);
export const useTopbarSlot = () => useContext(TopbarSlot);
