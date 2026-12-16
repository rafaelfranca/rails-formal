// A resolve hook for Node: the Action Cable client imports "./logger", and
// Node wants "./logger.js".
export async function resolve(specifier, context, nextResolve) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/.test(specifier)) specifier += ".js"
  return nextResolve(specifier, context)
}
