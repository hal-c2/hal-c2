const REPO = "hal-c2/hal-c2";

export const RELEASES_URL = `https://github.com/${REPO}/releases`;

// HAL-C2 publishes one release per version, tagged v<version> (.github/workflows/release.yml),
// and release candidates (v<version>-rc.N) as prereleases. The `latest` endpoint answers the
// newest published release that is neither a draft nor a prerelease, however many release
// candidates came after it, and 404s until there is one (the page then links to all releases).
const LATEST_API_URL = `https://api.github.com/repos/${REPO}/releases/latest`;
const CACHE_KEY = "hal-c2-mc-release";

export interface ReleaseAsset {
  name: string;
  browser_download_url: string;
}

export interface Release {
  tag_name: string;
  html_url: string;
  published_at: string;
  prerelease?: boolean;
  assets: ReleaseAsset[];
}

export async function fetchLatestRelease(): Promise<Release> {
  const cached = sessionStorage.getItem(CACHE_KEY);
  if (cached) return JSON.parse(cached);

  const response = await fetch(LATEST_API_URL);
  const release: Release | undefined = response.ok ? await response.json() : undefined;
  if (!release?.tag_name?.startsWith("v") || release.prerelease) {
    throw new Error("No published HAL-C2 release yet");
  }

  sessionStorage.setItem(CACHE_KEY, JSON.stringify(release));
  return release;
}
