package com.umbra.audit.app.callers;

import com.umbra.audit.core.pipeline.Pipeline;

public final class Caller03 {
    public String run() {
        return new Pipeline().stage("item-03");
    }
}
