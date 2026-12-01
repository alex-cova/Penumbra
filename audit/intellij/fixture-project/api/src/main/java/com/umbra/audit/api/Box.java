package com.umbra.audit.api;

public final class Box<T> {
    public static final class Entry<T> {
        public final T value;

        public Entry(T value) {
            this.value = value;
        }
    }

    private final Entry<T> entry;

    public Box(T value) {
        this.entry = new Entry<>(value);
    }

    public T get() {
        return entry.value;
    }
}
