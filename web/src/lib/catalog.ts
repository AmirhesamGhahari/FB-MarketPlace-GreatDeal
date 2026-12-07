// The list of categories and products of ONE city, fetched once per build and shared by every page (menus, hubs, sitemap, search).
// A module runs once and its variables stay alive for the whole build, so the first call fetches and the rest reuse it. Every
// function takes the city (market key) first: the same product has different numbers in each city.
import {
  getCategories,
  getCategoryProducts,
  getListingsAll,
  getProduct,
  getSeries,
  getTopDeals,
  type CategoryProductCard,
} from "./api";
import { getEnabledMarkets } from "./markets";

// The API's category keys use underscores (apple_watch). URLs use hyphens (apple-watch), which search engines read as word
// separators, so `category_key` here is the URL form. Only the calls to the API convert back (toApiKey).
export const toUrlKey = (key: string) => key.replaceAll("_", "-");
export const toApiKey = (urlKey: string) => urlKey.replaceAll("-", "_");

// Names that read better in titles such as "Used Smart Ring Prices in Toronto" than the database's own name.
const CATEGORY_NAME_OVERRIDES: Record<string, string> = { smart_rings: "Smart Ring" };

// Products with the most listings first (a fair way to choose which models to show when space is short).
export const byPopularity = (a: CategoryProductCard, b: CategoryProductCard) => (b.listings_30d ?? 0) - (a.listings_30d ?? 0);

export type CatalogCategory = {
  category_key: string; // URL form, see above
  category_name: string;
  products: CategoryProductCard[];
};

export type Catalog = {
  categories: CatalogCategory[];
  data_as_of: string;
};

// A catalog product without enough data in this city has no product page there (the numbers need at least 10 listings in 30 days).
export const hasData = (product: CategoryProductCard) => product.has_enough_data;

const categoriesList = (() => {
  let cached: ReturnType<typeof getCategories> | undefined;
  return () => (cached ??= getCategories());
})();

const catalogs = new Map<string, Promise<Catalog>>();

async function load(market: string): Promise<Catalog> {
  const { data: categories, data_as_of } = await categoriesList();
  const loaded = await Promise.all(
    categories.map(async (category) => {
      const { products } = (await getCategoryProducts(market, category.category_key)).data;
      return {
        category_key: toUrlKey(category.category_key),
        category_name: CATEGORY_NAME_OVERRIDES[category.category_key] ?? category.category_name,
        products,
      };
    }),
  );
  // A category with no model that has data in this city does not exist there: no menu entry, no pages.
  return { categories: loaded.filter((category) => category.products.some(hasData)), data_as_of };
}

// Storing the promise (not the result) means pages that ask at the same moment share one fetch.
export function getCatalog(market: string): Promise<Catalog> {
  let catalog = catalogs.get(market);
  if (!catalog) {
    catalog = load(market);
    catalogs.set(market, catalog);
  }
  return catalog;
}

// The top deals of a category in a city, fetched once per category and build: every product page of the category needs them.
const dealsCache = new Map<string, ReturnType<typeof getTopDeals>>();
export function getCategoryDeals(market: string, categoryKey: string) {
  const key = `${market}/${categoryKey}`;
  let deals = dealsCache.get(key);
  if (!deals) {
    deals = getTopDeals(market, toApiKey(categoryKey));
    dealsCache.set(key, deals);
  }
  return deals;
}

// Every category page of the site as getStaticPaths entries: /{market}/{category}/ and the hub pages share this list.
export async function getCategoryPaths() {
  const markets = await getEnabledMarkets();
  const perMarket = await Promise.all(
    markets.map(async ({ market_key }) => {
      const { categories } = await getCatalog(market_key);
      return categories.map((category) => ({ params: { market: market_key, category: category.category_key } }));
    }),
  );
  return perMarket.flat();
}

// Every product page of the site as getStaticPaths entries: /{market}/{category}/{slug}/ and its section pages share this list.
export async function getProductPaths() {
  const markets = await getEnabledMarkets();
  const perMarket = await Promise.all(
    markets.map(async ({ market_key }) => {
      const { categories } = await getCatalog(market_key);
      return categories.flatMap((category) =>
        category.products
          .filter(hasData)
          .map((product) => ({ params: { market: market_key, category: category.category_key, slug: product.slug } })),
      );
    }),
  );
  return perMarket.flat();
}

// Listing totals of a category in a city: the sum over its models with data, for the last 7 and the last 30 days.
export async function getCategoryTotals(market: string, category: CatalogCategory) {
  const models = category.products.filter(hasData);
  const summaries = await Promise.all(models.map(async (product) => (await getProductSummary(market, product.slug)).data));
  return {
    models: models.length,
    listings7d: summaries.reduce((sum, summary) => sum + (summary.listings_7d ?? 0), 0),
    listings30d: summaries.reduce((sum, summary) => sum + (summary.listings_30d ?? 0), 0),
  };
}

// The chart series of a product in a city, fetched once per build: the overview, insights and category pages all use it.
const seriesCache = new Map<string, ReturnType<typeof getSeries>>();
export function getProductSeries(market: string, slug: string) {
  const key = `${market}/${slug}`;
  let series = seriesCache.get(key);
  if (!series) {
    series = getSeries(market, slug);
    seriesCache.set(key, series);
  }
  return series;
}

// All recent listings of a product in a city, for the static listings file (src/pages/data/listings/[market]/[category]/[slug].json.ts).
// Never throws: a model whose listings cannot be fetched is reported as null, and the caller decides whether that stops the build.
const listingsCache = new Map<string, Promise<Awaited<ReturnType<typeof getListingsAll>> | null>>();
export function getProductListings(market: string, slug: string) {
  const key = `${market}/${slug}`;
  let listings = listingsCache.get(key);
  if (!listings) {
    listings = getListingsAll(market, slug).catch((error) => {
      console.warn(`[listings] no listings for ${market}/${slug}: ${error}`);
      return null;
    });
    listingsCache.set(key, listings);
  }
  return listings;
}

// The summary (headline numbers) of a product in a city, fetched once per build and shared by its pages and the footer.
const summaryCache = new Map<string, ReturnType<typeof getProduct>>();
export function getProductSummary(market: string, slug: string) {
  const key = `${market}/${slug}`;
  let summary = summaryCache.get(key);
  if (!summary) {
    summary = getProduct(market, slug);
    summaryCache.set(key, summary);
  }
  return summary;
}

// When the price data of a city was last updated: the OLDEST update time among its products, so every number shown is at least
// this fresh (the catalog's own timestamp only says when the product list was built).
export async function getPricesUpdatedAt(market: string): Promise<string> {
  const catalog = await getCatalog(market);
  const slugs = catalog.categories.flatMap((category) => category.products.filter(hasData).map((product) => product.slug));
  const stamps = await Promise.all(slugs.map(async (slug) => (await getProductSummary(market, slug)).data_as_of));
  if (stamps.length === 0) return catalog.data_as_of;
  return stamps.reduce((oldest, stamp) => (new Date(stamp) < new Date(oldest) ? stamp : oldest));
}

// Puts the first item of a list sorted from the most to the least important in the middle and the rest around it, in order:
// [a, b, c, d, e] becomes [e, c, a, b, d]. `center` is the position of the first item in the result.
export function aroundCenter<T>(sortedDescending: T[]): { items: T[]; center: number } {
  const left: T[] = [];
  const right: T[] = [];
  sortedDescending.slice(1).forEach((item, index) => (index % 2 === 0 ? right : left).push(item));
  return { items: [...left.reverse(), ...sortedDescending.slice(0, 1), ...right], center: left.length };
}

// The categories with the most listings in the last 30 days first.
export async function sortCategoriesByListings(market: string, categories: CatalogCategory[]): Promise<CatalogCategory[]> {
  const totals = await Promise.all(
    categories.map(async (category) => ({ category, listings: (await getCategoryTotals(market, category)).listings30d })),
  );
  return totals.sort((a, b) => b.listings - a.listings).map((entry) => entry.category);
}
