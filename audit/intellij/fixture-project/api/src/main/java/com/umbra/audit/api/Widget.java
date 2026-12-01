package com.umbra.audit.api;

/** A value object. The word Widget also appears in comments and strings elsewhere. */
public final class Widget {
    private final String id;
    private final String label;
    private final int weight;

    public Widget(String id, String label, int weight) {
        this.id = id;
        this.label = label;
        this.weight = weight;
    }

    public String id() { return id; }
    public String label() { return label; }
    public int weight() { return weight; }
    public String tag() { return label; }
    public String region() { return "us"; }
    public String owner() { return "audit"; }
    public int revision() { return weight; }
    public String channel() { return "stable"; }
}
