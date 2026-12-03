package com.umbra.audit.core.pipeline;

public final class Pipeline {
    public String stage/*CARET:pipeline-stage*/(String item/*CARET:pipeline-item*/) {
        return item.trim();
    }

    String note/*CARET:pipeline-note*/(String item) {
        return item;
    }

    public String announce/*CARET:pipeline-announce*/(String item) {
        return item;
    }

    public void use(String item) {
        note(item);
        announce(item);
    }
}
