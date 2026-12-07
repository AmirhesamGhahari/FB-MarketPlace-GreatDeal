// The cities of the site (Toronto, Vancouver, Calgary ...). Every page of the site belongs to one city and lives under /{city}/.
// The list comes from the API (GET /v1/markets: only cities switched on with `site_enabled` in transform/seeds/markets.csv), fetched
// once per build. A city with no product that has enough data yet is left out, so it has no pages and no picker card until it fills up.
import { getMarkets, type Market } from "./api";

let cached: Promise<Market[]> | undefined;

// Storing the promise (not the result) means pages that ask at the same moment share one fetch.
export function getEnabledMarkets(): Promise<Market[]> {
  cached ??= getMarkets().then((response) => response.data.filter((market) => market.products_with_enough_data.length > 0));
  return cached;
}

export async function getMarket(marketKey: string): Promise<Market> {
  const market = (await getEnabledMarkets()).find((entry) => entry.market_key === marketKey);
  if (!market) throw new Error(`Unknown or disabled market "${marketKey}"`);
  return market;
}

// getStaticPaths entries for the pages that exist once per city (/{city}/, /{city}/categories/, ...).
export async function getMarketPaths() {
  return (await getEnabledMarkets()).map((market) => ({ params: { market: market.market_key } }));
}

// A link inside a city: marketLink("toronto", "iphone/iphone-16-pro-max/") is "/toronto/iphone/iphone-16-pro-max/".
export const marketLink = (market: string, path = "") => `/${market}/${path}`;

// The city of the page being built, from the {market} part of its address (undefined on pages that are not inside a city,
// such as the city picker, About and Privacy). Components call this with their `Astro` object.
export const marketOf = (astro: { params: Record<string, string | undefined> }): string | undefined => astro.params.market;
