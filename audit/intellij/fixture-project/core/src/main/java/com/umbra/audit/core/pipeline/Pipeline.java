package com.umbra.audit.core.pipeline;

public final class Pipeline {
    public String stage/*CARET:pipeline-stage*/(String item/*CARET:pipeline-item*/) {
        return item.trim();
    }
}
