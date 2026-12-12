// Files imported with `with { type: "file" }` come back as the path Bun serves them from.
declare module "*.wasm" {
  const path: string;
  export default path;
}
declare module "*.scm" {
  const path: string;
  export default path;
}
