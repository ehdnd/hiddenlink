package app.hiddenlink.lab;

import android.content.Intent;

/** 시험이 화면에 시키는 일. */
interface Page {
    void open(Intent window);

    /** 위에 뜬 창을 치우고 이 앱의 화면을 앞으로 가져온다. 되었으면 true */
    boolean comeBack() throws InterruptedException;

    /** 이 앱의 화면이 맨 앞에 올 때까지 기다린다. 그 안에 오지 않으면 false */
    boolean inFront(long ms) throws InterruptedException;
}
