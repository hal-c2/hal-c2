import {
  afterAll,
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it as bunIt,
} from "bun:test";
import * as Cause from "effect/Cause";
import type * as Duration from "effect/Duration";
import * as Effect from "effect/Effect";
import * as Exit from "effect/Exit";
import * as Layer from "effect/Layer";
import * as Scope from "effect/Scope";
import * as TestClock from "effect/testing/TestClock";
import * as TestConsole from "effect/testing/TestConsole";

export { afterAll, afterEach, beforeAll, beforeEach, describe, expect };

const TestEnv = Layer.mergeAll(TestConsole.layer, TestClock.layer());

export type TestTimeout = number | { readonly timeout?: number };

export interface EffectTest<R> {
  <A, E>(name: string, self: () => Effect.Effect<A, E, R>, timeout?: TestTimeout): void;
}

export interface EffectTester<R> extends EffectTest<R> {
  readonly skip: EffectTest<R>;
  readonly only: EffectTest<R>;
  readonly skipIf: (condition: unknown) => EffectTest<R>;
  readonly runIf: (condition: unknown) => EffectTest<R>;
  readonly fails: EffectTest<R>;
  readonly each: <const T>(
    cases: ReadonlyArray<T>,
  ) => <A, E>(
    name: string,
    self: (arg: T) => Effect.Effect<A, E, R>,
    timeout?: TestTimeout,
  ) => void;
}

export interface LayerOptions {
  readonly memoMap?: Layer.MemoMap;
  readonly timeout?: Duration.Input;
  readonly excludeTestServices?: boolean;
}

export interface EffectMethodsNonLive<R = never> {
  readonly effect: EffectTester<R | Scope.Scope>;
  readonly layer: <R2, E>(
    layer: Layer.Layer<R2, E, R>,
    options?: LayerOptions,
  ) => {
    (f: (it: EffectItNonLive<R | R2>) => void): void;
    (name: string, f: (it: EffectItNonLive<R | R2>) => void): void;
  };
}

export interface EffectMethods<R = never> extends EffectMethodsNonLive<R> {
  readonly live: EffectTester<R | Scope.Scope>;
}

export type EffectItNonLive<R = never> = typeof bunIt & EffectMethodsNonLive<R>;
export type EffectIt<R = never> = typeof bunIt & EffectMethods<R>;

export interface Assert {
  strictEqual<T>(actual: T, expected: T, message?: string): void;
  equal<T>(actual: T, expected: T, message?: string): void;
  deepEqual<T>(actual: T, expected: T, message?: string): void;
  deepStrictEqual<T>(actual: T, expected: T, message?: string): void;
  match(actual: string, expected: RegExp, message?: string): void;
  fail(message?: string): never;
  ok(value: unknown, message?: string): asserts value;
  lengthOf(actual: { readonly length: number }, expected: number, message?: string): void;
  isTrue(value: unknown, message?: string): asserts value is true;
  isFalse(value: unknown, message?: string): asserts value is false;
}

const runPromise = <A, E>(effect: Effect.Effect<A, E, never>): Promise<A> =>
  Effect.runPromise(
    Effect.gen(function* () {
      const exit = yield* Effect.exit(effect);
      if (Exit.isFailure(exit)) {
        const errors = Cause.prettyErrors(exit.cause);
        for (const error of errors) {
          yield* Effect.logError(error);
        }
      }
      return yield* exit;
    }),
  );

const toTimeoutMs = (timeout?: TestTimeout): number | undefined =>
  typeof timeout === "number" ? timeout : timeout?.timeout;

const makeTester = <R>(
  mapEffect: <A, E>(effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E, never>,
): EffectTester<R> => {
  const run = <A, E>(self: () => Effect.Effect<A, E, R>) =>
    runPromise(mapEffect(Effect.suspend(self)));

  const fn: EffectTest<R> = (name, self, timeout) => {
    bunIt(name, () => run(self), toTimeoutMs(timeout));
  };

  const skip: EffectTest<R> = (name, self, timeout) => {
    bunIt.skip(name, () => run(self), toTimeoutMs(timeout));
  };

  const only: EffectTest<R> = (name, self, timeout) => {
    bunIt.only(name, () => run(self), toTimeoutMs(timeout));
  };

  const skipIf =
    (condition: unknown): EffectTest<R> =>
    (name, self, timeout) => {
      bunIt.skipIf(Boolean(condition))(name, () => run(self), toTimeoutMs(timeout));
    };

  const runIf =
    (condition: unknown): EffectTest<R> =>
    (name, self, timeout) => {
      bunIt.if(Boolean(condition))(name, () => run(self), toTimeoutMs(timeout));
    };

  const fails: EffectTest<R> = (name, self, timeout) => {
    bunIt.failing(name, () => run(self), toTimeoutMs(timeout));
  };

  const each: EffectTester<R>["each"] =
    <const T>(cases: ReadonlyArray<T>) =>
    <A, E>(name: string, self: (arg: T) => Effect.Effect<A, E, R>, timeout?: TestTimeout) => {
      bunIt.each(cases as Array<T>)(name, (arg: T) => run(() => self(arg)), toTimeoutMs(timeout));
    };

  return Object.assign(fn, { skip, only, skipIf, runIf, fails, each });
};

type AnyFunction = (...args: Array<any>) => any;

const wrapScopeFunction = <T extends AnyFunction>(fn: T, owner: unknown): T =>
  new Proxy(fn, {
    apply(target, _thisArg, argArray) {
      return Reflect.apply(target, owner, argArray);
    },
    get(target, property) {
      const value = Reflect.get(target, property, target);
      return typeof value === "function" ? wrapScopeFunction(value as AnyFunction, target) : value;
    },
  });

const makeItProxy = <T extends object>(overrides: T): typeof bunIt & T =>
  new Proxy(bunIt, {
    apply(target, _thisArg, argArray) {
      return Reflect.apply(target, target, argArray);
    },
    get(target, property) {
      if (Object.hasOwn(overrides, property)) {
        return Reflect.get(overrides, property);
      }
      const value = Reflect.get(target, property, target);
      return typeof value === "function" ? wrapScopeFunction(value as AnyFunction, target) : value;
    },
  }) as typeof bunIt & T;

export const layer =
  <R, E>(layer_: Layer.Layer<R, E>, options?: LayerOptions) =>
  (
    ...args: [(it: EffectItNonLive<R>) => void] | [string, (it: EffectItNonLive<R>) => void]
  ): void => {
    const excludeTestServices = options?.excludeTestServices ?? false;
    const withTestEnv = excludeTestServices ? layer_ : Layer.provideMerge(layer_, TestEnv);
    const memoMap = options?.memoMap ?? Layer.makeMemoMapUnsafe();
    const scope = Scope.makeUnsafe();
    const contextEffect = Layer.buildWithMemoMap(withTestEnv, memoMap, scope).pipe(
      Effect.orDie,
      Effect.cached,
      Effect.runSync,
    );

    let closed = false;
    const closeScope = () => {
      if (closed) {
        return Promise.resolve();
      }
      closed = true;
      return runPromise(Scope.close(scope, Exit.void));
    };

    const layeredIt: EffectItNonLive<R> = makeItProxy<EffectMethodsNonLive<R>>({
      effect: makeTester<R | Scope.Scope>((effect) =>
        Effect.flatMap(contextEffect, (context) =>
          effect.pipe(Effect.scoped, Effect.provide(context)),
        ),
      ),
      layer<R2, E2>(nestedLayer: Layer.Layer<R2, E2, R>, nestedOptions?: LayerOptions) {
        return layer(Layer.provideMerge(nestedLayer, withTestEnv), {
          ...nestedOptions,
          memoMap: Layer.forkMemoMapUnsafe(memoMap),
          excludeTestServices,
        });
      },
    });

    const register = (callback: (it: EffectItNonLive<R>) => void) => {
      beforeAll(() => runPromise(Effect.asVoid(contextEffect)));
      afterAll(() => closeScope());
      callback(layeredIt);
    };

    if (args.length === 1) {
      register(args[0]);
      return;
    }
    describe(args[0], () => register(args[1]));
  };

export const it: EffectIt = makeItProxy<EffectMethods>({
  effect: makeTester<Scope.Scope>((effect) => effect.pipe(Effect.scoped, Effect.provide(TestEnv))),
  live: makeTester<Scope.Scope>((effect) => effect.pipe(Effect.scoped)),
  layer,
});

export const assert: Assert = {
  strictEqual<T>(actual: T, expected: T, message?: string): void {
    expect(actual, message).toBe(expected);
  },
  equal<T>(actual: T, expected: T, message?: string): void {
    expect(actual, message).toBe(expected);
  },
  deepEqual<T>(actual: T, expected: T, message?: string): void {
    expect(actual, message).toEqual(expected);
  },
  deepStrictEqual<T>(actual: T, expected: T, message?: string): void {
    expect(actual, message).toStrictEqual(expected);
  },
  match(actual: string, expected: RegExp, message?: string): void {
    expect(actual, message).toMatch(expected);
  },
  fail(message?: string): never {
    throw new Error(message ?? "assert.fail()");
  },
  ok(value: unknown, message?: string): asserts value {
    expect(Boolean(value), message).toBe(true);
  },
  lengthOf(actual: { readonly length: number }, expected: number, message?: string): void {
    expect(actual, message).toHaveLength(expected);
  },
  isTrue(value: unknown, message?: string): asserts value is true {
    expect(value, message).toBe(true);
  },
  isFalse(value: unknown, message?: string): asserts value is false {
    expect(value, message).toBe(false);
  },
};

declare module "bun:test" {
  interface Matchers<T = unknown> {
    toBe(expected: unknown): void;
    toEqual(expected: unknown): void;
    toStrictEqual(expected: unknown): void;
    toContain(expected: unknown): void;
    toContainEqual(expected: unknown): void;
  }

  interface Describe<T extends Readonly<Array<any>>> {
    each<U extends Readonly<[any, ...Array<any>]>>(table: ReadonlyArray<U>): Describe<[...U]>;
    each<U extends Array<any>>(table: ReadonlyArray<U>): Describe<[...U]>;
    each<const U>(table: ReadonlyArray<U>): Describe<[U]>;
  }

  interface Test<T extends ReadonlyArray<unknown>> {
    each<U extends Readonly<[unknown, ...Array<unknown>]>>(table: ReadonlyArray<U>): Test<U>;
    each<U extends Array<unknown>>(table: ReadonlyArray<U>): Test<U>;
    each<const U>(table: ReadonlyArray<U>): Test<[U]>;
  }
}
