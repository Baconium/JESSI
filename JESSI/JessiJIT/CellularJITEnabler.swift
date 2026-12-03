//
//  CellularJITEnabler.swift
//  JESSI
//
//  Created by DoingRandomThings on 11/1/26.
//


import Foundation
import UIKit
import SwiftUI

final class CellularJITEnabler {
    func setAirplaneMode(enabled: Bool) {
        var urlComponents = URLComponents()
        urlComponents.scheme = "shortcuts"
        urlComponents.host = "run-shortcut"
        urlComponents.queryItems = [URLQueryItem(name: "name", value: "JESSI%20Cellular%20Manager"),
                                    URLQueryItem(name: "input", value: "text"),
                                    URLQueryItem(name: "text", value: (enabled ? "TurnOn" : "TurnOff")
                                                
                                                /* + (isLivecontainer ? " LiveContainer" : " Standalone")
                                                 
                                                 This code here would append the right string so the shortcut would understand it.
                                                 
                                                 */
                                                 
                                                )]
        
        // TODO: now we need to open the URL
        // This is where I got stuck
        // We also need to actually get the user to load the shortcut
    }
}
